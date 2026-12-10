param([switch]$IncludeMontaje)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$parseFiles=@(Get-ChildItem -LiteralPath $root -File -Filter '*.ps1')+@(Get-ChildItem -LiteralPath (Join-Path $root 'instalacion') -File -Filter '*.ps1')
$optionalHdrTools=Join-Path $root 'HDR10plus-a-HDR10'
$optionalHdrItem=Get-Item -LiteralPath $optionalHdrTools -Force -ErrorAction SilentlyContinue
if($optionalHdrItem -and (-not $optionalHdrItem.Target -or (Test-Path -LiteralPath $optionalHdrItem.Target -PathType Container))){$parseFiles+=@(Get-ChildItem -LiteralPath $optionalHdrTools -File -Filter '*.ps1')}
foreach($file in $parseFiles){$tokens=$null;$errors=$null;[void][Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$errors);if($errors.Count){throw "Sintaxis incorrecta: $($file.Name): $errors"}}
Write-Host "POWERSHELL_SYNTAX_OK ($($parseFiles.Count) scripts)"
# Los tests no pueden tocar el historial real: se apuntan sus entradas actuales y al final se
# comprueba que no ha aparecido ninguna que apunte a carpetas de prueba de %TEMP%.
$realHistory=Join-Path $env:APPDATA 'HDZ-Studio\Historial'
$historyBefore=@{};if(Test-Path -LiteralPath $realHistory){Get-ChildItem -LiteralPath $realHistory -File -Filter '*.json'|ForEach-Object{$historyBefore[$_.Name]=$true}}
& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'Test-HistoryIsolation.ps1'); if($LASTEXITCODE -ne 0){throw 'El historial de las pruebas no está aislado'}
& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'Test-PublicSafety.ps1'); if($LASTEXITCODE -ne 0){throw 'Hay datos privados en los archivos publicables'}
# Las pruebas web usan Playwright: HDZ_PLAYWRIGHT, el runtime local de Codex si existe, o el paquete global.
if(-not $env:HDZ_PLAYWRIGHT){
    $codexPlaywright=Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\node\node_modules\playwright'
    if(Test-Path -LiteralPath $codexPlaywright){$env:HDZ_PLAYWRIGHT=$codexPlaywright}
}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Resolution.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló la clasificación de resolución'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-AudioBitrateNames.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló el bitrate en nombres de audio'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-SinglePass.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló la lectura única de pistas (DTS/PGS)'}
& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'Test-Ocr.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló el OCR de PGS a SRT'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-UpdatePrivileges.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló la actualización con permisos e instalación personal'}
foreach($test in @('Test-Media.ps1','Test-Plataformas.ps1','Test-Hybrid.ps1','Test-HibridosNombres.ps1','Test-CierresMotor.ps1','Test-CaptureHidden.ps1','Test-CapturePreviews.ps1','Test-CaptureTabs.ps1','Test-TabCrossing.ps1','Test-ImageHosts.ps1','Test-ScreenshotBbcode.ps1','Test-RefreshLogos.ps1','Test-LatestTorrent.ps1','Test-Gui.ps1','Test-VideoSelection.ps1','Test-TorrentLoad.ps1','Test-Disco.ps1','Test-BdinfoGenerar.ps1','Test-Updater.ps1','Test-UpdateNetwork.ps1','Test-UpdateButtons.ps1')) {
    & pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot $test)
    if($LASTEXITCODE -ne 0){throw "Falló $test"}
}
& node (Join-Path $PSScriptRoot 'test_web.cjs'); if($LASTEXITCODE -ne 0){throw 'Falló la web'}
& node (Join-Path $PSScriptRoot 'test_web_file_picker.cjs'); if($LASTEXITCODE -ne 0){throw 'Falló el selector de vídeos web'}
& node (Join-Path $PSScriptRoot 'test_web_update.cjs'); if($LASTEXITCODE -ne 0){throw 'Falló el botón de actualización web'}
& node (Join-Path $PSScriptRoot 'test_web_logos.cjs'); if($LASTEXITCODE -ne 0){throw 'Falló la interfaz de logos web'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-RemoteServer.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló el control remoto local'}
if($IncludeMontaje){& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Montaje.ps1');if($LASTEXITCODE -ne 0){throw 'Falló el montaje completo'}}
if($IncludeMontaje){foreach($format in @('480i','576i')){& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Montaje.ps1') -VideoFormat $format;if($LASTEXITCODE -ne 0){throw "Falló el montaje SD $format"}}}
if($IncludeMontaje){foreach($mode in @('INDIVIDUAL','PACK','AMBOS')){& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Montaje.ps1') -CaptureFailure -TorrentMode $mode;if($LASTEXITCODE -ne 0){throw "Las capturas bloquean el torrent $mode"}}}
if($IncludeMontaje){& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-MontajeSrtPorCapitulo.ps1');if($LASTEXITCODE -ne 0){throw 'Los SRT de un capítulo se mezclan con los de otros'}}
if($IncludeMontaje){& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-SubTiposPista.ps1');if($LASTEXITCODE -ne 0){throw 'Falló el tipo/idioma por pista de los subtítulos'}}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-TrackLanguages.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló la corrección de idiomas por pista'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-SubtitleTypes.ps1'); if($LASTEXITCODE -ne 0){throw 'Falló el selector de tipos de subtítulos (SDH y duplicados)'}
& node (Join-Path $PSScriptRoot 'test_web_languages.cjs'); if($LASTEXITCODE -ne 0){throw 'Falló la corrección de idiomas web'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-AudioTracks.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la selección por pista de audio'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-AudioTracks.ps1') -Remix;if($LASTEXITCODE -ne 0){throw 'Falló la selección por pista en remezcla'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-AudioUnd.ps1');if($LASTEXITCODE -ne 0){throw 'Falló quitar los audios sin idioma'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-AudioIdiomaCorregido.ps1');if($LASTEXITCODE -ne 0){throw 'Falló procesar tras corregir los idiomas de audio a uno solo'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-MiniaturaVideo.ps1');if($LASTEXITCODE -ne 0){throw 'Falló descartar la miniatura PNG guardada como pista de vídeo'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-TemporalFallido.ps1');if($LASTEXITCODE -ne 0){throw 'Falló limpiar el temporal Ensamblaje_ de un episodio fallido'}
& node (Join-Path $PSScriptRoot 'test_web_audio_tracks.cjs');if($LASTEXITCODE -ne 0){throw 'Falló la selección por pista web'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-SubTracks.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la selección por pista de subtítulos'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-FiltroFilas.ps1');if($LASTEXITCODE -ne 0){throw 'Falló sincronizar los chips de idioma/tipo con las pistas'}
& node (Join-Path $PSScriptRoot 'test_web_sub_tracks.cjs');if($LASTEXITCODE -ne 0){throw 'Falló la selección de subtítulos web'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Interface.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la nueva distribución WPF'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-AcordeonArchivos.ps1');if($LASTEXITCODE -ne 0){throw 'Falló las opciones plegables por archivo o aplicar el primero al resto'}
& node (Join-Path $PSScriptRoot 'test_web_interface.cjs');if($LASTEXITCODE -ne 0){throw 'Falló la nueva distribución web'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Design.ps1');if($LASTEXITCODE -ne 0){throw 'Falló el diseño compartido WPF'}
& node (Join-Path $PSScriptRoot 'test_workspace_visual.cjs');if($LASTEXITCODE -ne 0){throw 'Falló el espacio de trabajo visual'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-Responsiveness.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la fluidez del escritorio'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-NumeracionEpisodios.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la numeración de episodios en orden natural'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-EpisodiosAlLanzar.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la numeración automática de episodios al lanzar'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-CarpetaInicial.ps1');if($LASTEXITCODE -ne 0){throw 'La carpeta de vídeos no arranca vacía'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-NombreFinal.ps1');if($LASTEXITCODE -ne 0){throw 'Falló el nombrado HDZ (códec, VOSE/Latino) o el modo tal cual'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-RemezclaIdentidad.ps1');if($LASTEXITCODE -ne 0){throw 'La remezcla pisa el título/año de Identidad'}
& pwsh -NoProfile -STA -File (Join-Path $PSScriptRoot 'Test-SerieEpisodios.ps1');if($LASTEXITCODE -ne 0){throw 'Falló la subida de series por episodios'}
& node (Join-Path $PSScriptRoot 'test_web_serie.cjs');if($LASTEXITCODE -ne 0){throw 'Falló la serie por episodios en la web'}
& node (Join-Path $PSScriptRoot 'test_responsiveness.cjs');if($LASTEXITCODE -ne 0){throw 'Falló la estabilidad de los controles web'}
$tempHdz=[IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')+'\hdz_'
$historyLeaks=@(if(Test-Path -LiteralPath $realHistory){Get-ChildItem -LiteralPath $realHistory -File -Filter '*.json'|Where-Object{-not $historyBefore.ContainsKey($_.Name)}|Where-Object{
    $e=Get-Content -LiteralPath $_.FullName -Raw|ConvertFrom-Json
    @(@($e.video,$e.torrent)+@($e.sources))|Where-Object{"$_".StartsWith($tempHdz,[StringComparison]::OrdinalIgnoreCase)}
}})
if($historyLeaks.Count){throw "Las pruebas escribieron $($historyLeaks.Count) entrada(s) en el historial real: $(($historyLeaks|Select-Object -First 3).Name -join ', ')"}
Write-Host 'REAL_HISTORY_UNTOUCHED_OK'
Write-Host 'ALL_LOCAL_TESTS_OK'
