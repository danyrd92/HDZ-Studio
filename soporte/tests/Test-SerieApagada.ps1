# «Es una serie» apagado con vídeos S01E0x en el nombre (caso real 1.57, «Solo renombrar»): el motor
# quitaba el capítulo y los episodios acababan con el MISMO nombre, «(2)», «(3)»… Ahora la GUI no
# deja lanzarlo, y si aun así llega al motor, el archivo se salta sin tocarlo.
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
function Assert($ok,$message){if(-not $ok){throw $message}}
$testRoot=Join-Path $env:TEMP ('hdz_test_serieoff_'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$ff=Join-Path $root 'bin/ffmpeg.exe'
$nombres=@(
    'Noche de Paz (2026) S01E01 90p AMZN WEB-DL DD 1.0 H.264-HDZ.mkv',
    'Noche de Paz (2026) S01E02 90p AMZN WEB-DL DD 1.0 H.264-HDZ.mkv',
    'Silent Night (2026) S01E03 90p AMZN WEB-DL DD 1.0 H.264-HDZ.mkv')
foreach($n in $nombres){
    & $ff -v error -f lavfi -i 'color=c=blue:s=160x90:r=24:d=1' -f lavfi -i 'sine=frequency=440:duration=1' -map 0:v -map 1:a -c:v libx264 -preset ultrafast -c:a ac3 -metadata:s:a:0 language=spa -shortest (Join-Path $testRoot $n)
    Assert ($LASTEXITCODE -eq 0) 'No se pudo crear el vídeo de prueba'
}
$env:HDZ_GUI_TEST='1'; $env:HDZ_GUI_TEST_DIR=$testRoot
$env:HDZ_HISTORY_TEST_DIR=Join-Path $testRoot 'history'
try {
    . (Join-Path $root 'HDZ-GUI.ps1')
    # Detector estricto: episodios sí; resoluciones, códecs y años no.
    Assert (Test-NombreConEpisodio 'Serie S01E03 2160p.mkv') 'S01E03'
    Assert (Test-NombreConEpisodio 'Serie.1x03.1080p.mkv') '1x03'
    Assert (-not (Test-NombreConEpisodio 'Peli (2019) 1920x1080 x265 DTS 5.1.mkv')) 'Una película con 1920x1080/x265 no es un episodio'
    Assert (-not (Test-NombreConEpisodio '2012 (2009) 2160p.mkv')) 'Un título numérico no es un episodio'

    $ui.navProyecto.IsChecked=$true
    Assert ([bool]$ui.swSerie.IsChecked) 'El análisis no detectó la serie'
    Set-ChipValor 'modoVideo' 'TAL_CUAL'
    Set-ChipValor 'torrent' 'NO'; Set-ChipValor 'capturasProy' 0
    $ui.cfgCarpetaProcesados.Text=''; $ui.cfgCarpetaTorrent.Text=''; $ui.txtAnnounce.Text=''; $ui.txtSalidaArchivo.Text=''

    # 1) Serie apagada: la GUI no lanza nada y explica por qué.
    $ui.swSerie.IsChecked=$false
    $script:testJobsMontaje=@()
    Iniciar-Montaje 'unico'
    Assert (@($script:testJobsMontaje).Count -eq 0) 'La GUI lanzó el trabajo con la serie apagada'
    Assert ("$($ui.lblEstado.Text)" -match 'Es una serie') "Aviso: $($ui.lblEstado.Text)"

    # 2) Serie activada: se lanza con un episodio por archivo.
    $ui.swSerie.IsChecked=$true
    Iniciar-Montaje 'unico'
    Assert (@($script:testJobsMontaje).Count -eq 1) "No se lanzó con la serie activada: $($ui.lblEstado.Text)"
    $job=$script:testJobsMontaje[0]
    $config=$job.CfgJson|ConvertFrom-Json
    Assert ($config.Proyecto.EsSerie -and "$($config.EpisodiosPorArchivo.($nombres[2]))" -eq 'S01E03') 'La configuración no lleva la serie y sus episodios'

    # 3) Motor: si llega una configuración de película igualmente, no toca ningún archivo.
    $config.Proyecto.EsSerie=$false
    $config.PSObject.Properties.Remove('EpisodiosPorArchivo')
    $config | Add-Member -NotePropertyName NumCapturas -NotePropertyValue 0 -Force
    $config | Add-Member -NotePropertyName ModoTorrent -NotePropertyValue 'NO' -Force
    [IO.File]::WriteAllText($job.CfgPath,($config|ConvertTo-Json -Depth 10),[Text.UTF8Encoding]::new($false))
    $stdout=Join-Path $testRoot 'engine-stdout.txt'; $stderr=Join-Path $testRoot 'engine-stderr.txt'
    $process=Start-Process pwsh -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$job.LauncherPath+'"')) -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    if(-not $process.WaitForExit(90000)){$process.Kill($true);throw "El motor no terminó: $testRoot"}
    Assert ($process.ExitCode -eq 2) "El motor debía acabar con incidencias (2) y acabó con $($process.ExitCode). Diagnóstico: $testRoot"
    $videos=@(Get-ChildItem -LiteralPath $testRoot -File -Filter '*.mkv' | ForEach-Object Name | Sort-Object)
    Assert (($videos -join '|') -eq ((@($nombres) | Sort-Object) -join '|')) "El motor renombró vídeos: $($videos -join ' | ')"
    Write-Host 'OK Test-SerieApagada: la GUI avisa y el motor no pierde el capítulo.'
} finally {
    Remove-Item Env:HDZ_GUI_TEST,Env:HDZ_GUI_TEST_DIR,Env:HDZ_HISTORY_TEST_DIR -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
