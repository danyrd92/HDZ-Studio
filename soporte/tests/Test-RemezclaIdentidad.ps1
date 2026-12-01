# Remezcla de serie: el título y el año son los que el usuario pone en Identidad.
# Caso real (Always On Call, 1.57): identidad «Servicio de Urgencias (2026)» escrita a mano; al activar
# la remezcla con la imagen de «Always.on.Call.S01E01…-XEBEC» la GUI re-identificaba desde ese nombre
# (sin año) y los episodios salían «Always on Call () S01E01 …».
$ErrorActionPreference='Stop'
$appRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$fixture=Join-Path $env:TEMP ('hdz_remezcla_identidad_'+[guid]::NewGuid().ToString('N'))
$dirVideo=Join-Path $fixture 'Always.on.Call.S01.2160p.NF.WEB-DL.DUAL.DDP5.1.Atmos.DV.HDR.H.265-XEBEC'
$dirAudio=Join-Path $fixture 'Servicio de urgencias'
foreach($d in $dirVideo,$dirAudio){[void][IO.Directory]::CreateDirectory($d)}
$video=Join-Path $dirVideo 'Always.on.Call.S01E01.Episode.1.2160p.NF.WEB-DL.DUAL.DDP5.1.Atmos.DV.HDR.H.265-XEBEC.mkv'
$audio=Join-Path $dirAudio 'Servicio de urgencias (2026) S01E01 1080p Netflix HDR10 EAC3 H265.mkv'
foreach($f in $video,$audio){
  & "$appRoot/bin/ffmpeg.exe" -v error -f lavfi -i 'color=c=blue:s=160x90:r=24:d=1' -f lavfi -i 'sine=frequency=440:duration=1' -map 0:v -map 1:a -c:v libx264 -preset ultrafast -c:a aac -metadata:s:a:0 language=spa -shortest $f
  if($LASTEXITCODE -ne 0){throw 'No se pudo crear el vídeo de prueba'}
}
$env:HDZ_GUI_TEST='1';$env:HDZ_HISTORY_TEST_DIR=Join-Path $fixture 'history'
function Assert($condition,$message){if(-not $condition){throw $message}}
try {
  . "$appRoot/HDZ-GUI.ps1"
  # 1) Remezcla desde cero con Identidad vacía: se autorrellena desde el vídeo de imagen.
  $ui.swRemezcla.IsChecked=$true
  Add-FilaRemezcla $dirVideo;Add-FilaRemezcla $dirAudio
  $script:remezclaCarpetas[0].Video.IsChecked=$true;$script:remezclaCarpetas[0].Audio.IsChecked=$false;$script:remezclaCarpetas[0].Subs.IsChecked=$false
  $script:remezclaCarpetas[1].Video.IsChecked=$false;$script:remezclaCarpetas[1].Audio.IsChecked=$true;$script:remezclaCarpetas[1].Subs.IsChecked=$true
  Lanzar-Escaneo
  Assert ("$($ui.txtTitulo.Text)" -eq 'Always on Call') "Identidad vacía no se autorrellena: '$($ui.txtTitulo.Text)'"
  # 2) El usuario escribe su identidad; cualquier cambio posterior de la remezcla la respeta.
  $ui.txtTitulo.Text='Servicio de Urgencias';$ui.txtAno.Text='2026'
  Lanzar-Escaneo
  Assert ("$($ui.txtTitulo.Text)" -eq 'Servicio de Urgencias' -and "$($ui.txtAno.Text)" -eq '2026') "Re-análisis de la remezcla pisa la identidad: '$($ui.txtTitulo.Text)' '$($ui.txtAno.Text)'"
  # 3) Caso real: identidad puesta con la carpeta normal y DESPUÉS se activa la remezcla.
  Reset-Todo
  $ui.txtCarpeta.Text=$dirAudio;Lanzar-Escaneo
  Assert ("$($ui.txtAno.Text)" -eq '2026') "La carpeta normal no identifica el año: '$($ui.txtAno.Text)'"
  $ui.txtTitulo.Text='Servicio de Urgencias'
  $ui.swRemezcla.IsChecked=$true
  Add-FilaRemezcla $dirVideo;Add-FilaRemezcla $dirAudio
  $script:remezclaCarpetas[0].Video.IsChecked=$true;$script:remezclaCarpetas[0].Audio.IsChecked=$false;$script:remezclaCarpetas[0].Subs.IsChecked=$false
  $script:remezclaCarpetas[1].Video.IsChecked=$false;$script:remezclaCarpetas[1].Audio.IsChecked=$true;$script:remezclaCarpetas[1].Subs.IsChecked=$true
  Lanzar-Escaneo
  Assert ("$($ui.txtTitulo.Text)" -eq 'Servicio de Urgencias') "Activar la remezcla pisa el título de Identidad: '$($ui.txtTitulo.Text)'"
  Assert ("$($ui.txtAno.Text)" -eq '2026') "Activar la remezcla borra el año de Identidad: '$($ui.txtAno.Text)'"
  # 4) Y lo que llega al motor es esa identidad.
  $script:testJobsMontaje=@()
  $ui.cfgCarpetaProcesados.Text='';$ui.cfgCarpetaTorrent.Text='';$ui.txtAnnounce.Text='';$ui.txtSalidaArchivo.Text=Join-Path $fixture 'output'
  Iniciar-Montaje 'unico'
  Assert (@($script:testJobsMontaje).Count -eq 1) "No se lanzó el montaje: $($ui.lblEstado.Text)"
  $cfg=$script:testJobsMontaje[0].CfgJson | ConvertFrom-Json
  Assert ("$($cfg.Proyecto.Titulo)" -eq 'Servicio de Urgencias' -and "$($cfg.Proyecto.Ano)" -eq '2026') "El motor recibe otra identidad: '$($cfg.Proyecto.Titulo)' '$($cfg.Proyecto.Ano)'"
  Write-Host 'OK Test-RemezclaIdentidad: la remezcla respeta el título y el año de Identidad.'
} finally {
  Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
