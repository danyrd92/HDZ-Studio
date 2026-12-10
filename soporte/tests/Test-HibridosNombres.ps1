# «Parejas híbridas con nombres distintos»: regla compartida (HDZ-Core), GUI y bloque real del motor.
# Medios sintéticos en %TEMP%: no toca películas ni la configuración del usuario.
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$env:PATH=(Join-Path $root 'bin')+';'+$env:PATH
$ProgressPreference='SilentlyContinue'
function Assert($condition,$message){if(-not $condition){throw $message}}

# ---- 1. Regla pura ----
. (Join-Path $root 'HDZ-Core.ps1')
function It($nombre,$dv){[pscustomobject]@{Nombre=$nombre;EsDV=$dv}}
# Un texto por grupo, con los miembros separados por «|» (evita que PowerShell desenrolle arrays).
function Grupos($items,$flex){$g=Get-HdzGruposVideo $items $flex;return [string[]]@($g.Keys | ForEach-Object { (@($g[$_] | ForEach-Object Nombre)) -join '|' })}

$serie=@((It 'Mi Serie.S01E01.2160p.DV.mkv' $true),(It 'My Show S01E01 HDR10.mkv' $false),(It 'Mi Serie.S01E02.DV.mkv' $true),(It 'My Show S01E02.mkv' $false),(It 'My Show S01E03.mkv' $false))
Assert ((Grupos $serie $false).Count -eq 5) 'Sin la opción se emparejan nombres distintos'
$g=Grupos $serie $true
Assert ($g.Count -eq 3) "Serie: se esperaban 3 grupos, hay $($g.Count)"
Assert ($g[0] -eq 'Mi Serie.S01E01.2160p.DV.mkv|My Show S01E01 HDR10.mkv') 'Serie: pareja E01 incorrecta'
Assert ($g[1] -eq 'Mi Serie.S01E02.DV.mkv|My Show S01E02.mkv') 'Serie: pareja E02 incorrecta'
Assert (Test-HdzParejasNombresDistintosAplicable $serie) 'Serie: la opción debería verse'
# E01 sin temporada casa con S01E01, como en la remezcla.
Assert ((Grupos @((It 'Show E01 DV.mkv' $true),(It 'Serie S01E01.mkv' $false)) $true).Count -eq 1) 'E01 no casa con S01E01'
# Ambigüedad: dos DV del mismo episodio no se reparten; dos sin DV tampoco forman pareja.
Assert ((Grupos @((It 'A S01E01 DV.mkv' $true),(It 'B S01E01 DV.mkv' $true),(It 'C S01E01.mkv' $false)) $true).Count -eq 3) 'Emparejó un episodio ambiguo'
Assert ((Grupos @((It 'A S01E01.mkv' $false),(It 'B S01E01.mkv' $false)) $true).Count -eq 2) 'Emparejó dos vídeos sin DV'
Assert (-not (Test-HdzParejasNombresDistintosAplicable @((It 'A S01E01.mkv' $false),(It 'B S01E01.mkv' $false)))) 'Opción visible sin ningún DV'
# Las parejas por nombre siguen igual y no cuentan como sueltas.
$porNombre=@((It 'X.S01E01.DV.mkv' $true),(It 'X.S01E01.HDR10.mkv' $false),(It 'Y S01E01.mkv' $false))
Assert ((Grupos $porNombre $true).Count -eq 2 -and (Grupos $porNombre $true)[0] -eq 'X.S01E01.DV.mkv|X.S01E01.HDR10.mkv') 'Rompió una pareja por nombre'
Assert (-not (Test-HdzParejasNombresDistintosAplicable $porNombre)) 'Opción visible sin DV suelto'
# Películas: solo con exactamente dos vídeos.
$pelis=@((It 'Pelicula Original (2020) DV.mkv' $true),(It 'The Movie 2020 HDR.mkv' $false))
Assert (Test-HdzParejasNombresDistintosAplicable $pelis) 'Película: la opción debería verse con dos vídeos'
Assert ((Grupos $pelis $true).Count -eq 1) 'Película: no se emparejaron los dos vídeos'
Assert ((Grupos $pelis $false).Count -eq 2) 'Película: emparejó sin la opción'
$tres=$pelis+@(It 'Otra Peli 2021.mkv' $false)
Assert (-not (Test-HdzParejasNombresDistintosAplicable $tres)) 'Película: la opción sigue visible con tres vídeos'
Assert ((Grupos $tres $true).Count -eq 3) 'Película: con tres vídeos no debe emparejar'
Assert (-not (Test-HdzParejasNombresDistintosAplicable @((It 'A 2020.mkv' $false),(It 'B 2020.mkv' $false)))) 'Película: opción visible sin DV'

# ---- 2. Medios sintéticos (DV perfil 5 real + HDR10) ----
$testRoot=Join-Path $env:TEMP ('hdz_hibridos_nombres_'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$base=Join-Path $testRoot 'base.hevc';$rpu=Join-Path $testRoot 'meta.rpu';$dvHevc=Join-Path $testRoot 'dv.hevc'
& ffmpeg -v error -f lavfi -i 'testsrc2=s=320x180:r=24:d=3' -vf 'format=yuv420p10le' -c:v libx265 -preset ultrafast -x265-params 'log-level=error' -f hevc $base
Assert ($LASTEXITCODE -eq 0) 'Fixture HEVC'
& dovi_tool generate -j (Join-Path $PSScriptRoot 'fixtures/hybrid-rpu.json') -o $rpu | Out-Null
Assert ($LASTEXITCODE -eq 0) 'Fixture RPU'
& dovi_tool inject-rpu --rpu-in $rpu $base -o $dvHevc | Out-Null
Assert ($LASTEXITCODE -eq 0) 'Fixture DV'
$dvTpl=Join-Path $testRoot 'tpl-dv.mkv';$hdrTpl=Join-Path $testRoot 'tpl-hdr.mkv'
& mkvmerge -q -o $dvTpl --default-duration '0:24fps' $dvHevc; Assert ($LASTEXITCODE -eq 0) 'MKV DV'
& mkvmerge -q -o $hdrTpl --default-duration '0:24fps' $base; Assert ($LASTEXITCODE -eq 0) 'MKV HDR10'
function Nuevo($dir,$nombre,$plantilla){[void][IO.Directory]::CreateDirectory($dir);$p=Join-Path $dir $nombre;Copy-Item -LiteralPath $plantilla -Destination $p;return $p}
$dirSerie=Join-Path $testRoot 'serie'
$pSerie=@((Nuevo $dirSerie 'Mi Serie.S01E01.2160p.DV.mkv' $dvTpl),(Nuevo $dirSerie 'My Show S01E01 HDR10.mkv' $hdrTpl),(Nuevo $dirSerie 'Mi Serie.S01E02.DV.mkv' $dvTpl),(Nuevo $dirSerie 'My Show S01E02.mkv' $hdrTpl))
$dirPeli=Join-Path $testRoot 'peli'
$pPeli=@((Nuevo $dirPeli 'Pelicula Original (2020) DV.mkv' $dvTpl),(Nuevo $dirPeli 'The Movie 2020 HDR.mkv' $hdrTpl))
$pTercera=Nuevo $dirPeli 'Otra Peli 2021.mkv' $hdrTpl

# ---- 3. Bloque real de agrupación del motor ----
$engine=Get-Content -LiteralPath (Join-Path $root 'HDZnew.ps1') -Raw
$start=$engine.IndexOf('# Agrupamos archivos para encontrar parejas')
$end=$engine.IndexOf('Write-Host "Detectados $($grupos.Count)',$start)
Assert ($start -ge 0 -and $end -gt $start) 'No se encuentra la agrupación del motor'
$bloqueMotor=[scriptblock]::Create($engine.Substring($start,$end-$start))
function Get-CfgGui($key){if($key -eq 'HibridosNombresDistintos'){return $script:cfgFlex};return $null}
$global:remixActivo=$false
function GruposMotor($paths,$flex){$script:cfgFlex=$flex;$todosLosArchivos=@($paths | ForEach-Object { Get-Item -LiteralPath $_ });. $bloqueMotor 6>$null;return $grupos}
$gm=@(GruposMotor $pSerie $true)
Assert ($gm.Count -eq 2 -and @($gm | Where-Object Count -eq 2).Count -eq 2) "Motor serie: se esperaban 2 parejas, hay $($gm.Count) grupos"
Assert (@(GruposMotor $pSerie $null).Count -eq 4) 'Motor: emparejó sin la opción'
$gm=@(GruposMotor $pPeli $true)
Assert ($gm.Count -eq 1 -and $gm[0].Count -eq 2 -and $gm[0].Group[0].Name -eq 'Pelicula Original (2020) DV.mkv') 'Motor película: pareja incorrecta'
Assert (@(GruposMotor ($pPeli+$pTercera) $true).Count -eq 3) 'Motor película: emparejó con tres vídeos'
$global:remixActivo=$true
Assert (@(GruposMotor $pPeli $true).Count -eq 2) 'Motor: emparejó por nombre distinto en remezcla'
$global:remixActivo=$false
Remove-Item Function:Get-CfgGui

# ---- 4. GUI ----
$env:HDZ_GUI_TEST='1';$env:HDZ_GUI_TEST_DIR=$testRoot
try {
    . (Join-Path $root 'HDZ-GUI.ps1')
    Set-VideosElegidos $pSerie
    Assert ($script:ultimoScan.Count -eq 4) 'GUI: no analizó los cuatro capítulos'
    Assert (@($script:ultimoScan | Where-Object { $_.Video.EsDV }).Count -eq 2) 'GUI: no detecta los DV sintéticos'
    Assert ("$($ui.cardHibridosNombres.Visibility)" -eq 'Visible') 'GUI serie: el interruptor no aparece'
    Assert ("$($ui.lblHibridosNombres.Text)" -match 'SxxEyy') 'GUI serie: falta explicar el emparejado por episodio'
    Assert (@($script:gruposLote).Count -eq 4) 'GUI: emparejó sin activar la opción'
    $ui.swHibridosNombres.IsChecked=$true
    Assert (@($script:gruposLote).Count -eq 2 -and @($script:gruposLote | Where-Object { @($_.Miembros).Count -eq 2 }).Count -eq 2) 'GUI serie: no forma las dos parejas'
    Assert ("$($ui.lblResumen.Text)" -match '2 híbrido') "GUI serie: resumen sin las parejas: $($ui.lblResumen.Text)"
    $ui.txtTitulo.Text='Hybrid Names Test'; $ui.txtAno.Text='2026'
    Set-ChipValor 'originales' 'INTACTO'; Set-ChipValor 'torrent' 'NO'; Set-ChipValor 'capturasProy' 0
    $script:testJobsMontaje=@()
    Iniciar-Montaje 'unico'
    Assert ($script:testJobsMontaje.Count -ge 1) 'GUI: no generó el trabajo de montaje'
    Assert (($script:testJobsMontaje[0].CfgJson | ConvertFrom-Json).HibridosNombresDistintos -eq $true) 'GUI: el motor no recibe la opción'
    $ui.swHibridosNombres.IsChecked=$false
    Assert (@($script:gruposLote).Count -eq 4) 'GUI: desactivar no deshace las parejas'

    Set-VideosElegidos $pPeli
    Assert ("$($ui.cardHibridosNombres.Visibility)" -eq 'Visible') 'GUI película: el interruptor no aparece con dos vídeos'
    $ui.swHibridosNombres.IsChecked=$true
    Assert (@($script:gruposLote).Count -eq 1) 'GUI película: no empareja los dos vídeos'
    Set-VideosElegidos ($pPeli+$pTercera)
    Assert ("$($ui.cardHibridosNombres.Visibility)" -eq 'Collapsed') 'GUI película: el interruptor sigue con tres vídeos'
    Assert (@($script:gruposLote).Count -eq 3) 'GUI película: empareja con tres vídeos'
    $script:testJobsMontaje=@()
    Iniciar-Montaje 'unico'
    foreach($job in @($script:testJobsMontaje)){Assert (-not ($job.CfgJson | ConvertFrom-Json).HibridosNombresDistintos) 'GUI: envía la opción con el interruptor oculto'}
    Write-Host "HIBRIDOS_NOMBRES_OK: regla, motor y GUI. $testRoot"
} finally { Remove-Item Env:HDZ_GUI_TEST,Env:HDZ_GUI_TEST_DIR -ErrorAction SilentlyContinue }
Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
