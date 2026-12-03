# OCR de PGS (HDZ-Ocr.ps1) sin red: lector .sup sintético, PNG, agrupado de palabras en filas,
# retoques del texto, idiomas y escritura del SRT. No llama a Google Lens.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $root 'HDZ-Ocr.ps1')
Initialize-HdzOcr
$testRoot = Join-Path $env:TEMP ('hdz_test_ocr_' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
function Assert($Condition, $Message) { if (-not $Condition) { throw $Message } }

try {
    # --- 1. .sup sintético ----------------------------------------------------
    function New-Seg([long]$pts, [int]$tipo, [byte[]]$datos) {
        $h = [byte[]]@(0x50, 0x47, (($pts -shr 24) -band 255), (($pts -shr 16) -band 255), (($pts -shr 8) -band 255), ($pts -band 255), 0, 0, 0, 0, $tipo, (($datos.Length -shr 8) -band 255), ($datos.Length -band 255))
        return $h + $datos
    }
    function New-Pcs([long]$pts, [int]$estado, [int]$objetos, [int]$x = 100, [int]$y = 900) {
        $d = [byte[]]@(7, 128, 4, 56, 0x10, 0, 1, $estado, 0, 0, $objetos)
        if ($objetos -gt 0) { $d += [byte[]]@(0, 0, 0, 0, ($x -shr 8), ($x -band 255), ($y -shr 8), ($y -band 255)) }
        return New-Seg $pts 0x16 $d
    }
    # Objeto 4x2: fila 1 = 4 píxeles color 1; fila 2 = 2 transparentes (color 0) + 2 color 1.
    $rle = [byte[]]@(0x00, 0x84, 0x01, 0x00, 0x00, 0x00, 0x02, 0x01, 0x01, 0x00, 0x00)
    $ods = [byte[]]@(0, 0, 0, 0xC0, 0, 0, ($rle.Length + 4), 0, 4, 0, 2) + $rle
    $pds = [byte[]]@(0, 0, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255)   # 0 transparente, 1 blanco
    $end = New-Seg 0 0x80 ([byte[]]@())
    $bytes = @()
    $bytes += New-Pcs (90 * 1000) 0x80 1; $bytes += New-Seg (90 * 1000) 0x14 $pds; $bytes += New-Seg (90 * 1000) 0x15 $ods; $bytes += $end
    $bytes += New-Pcs (90 * 2000) 0x40 1; $bytes += New-Seg (90 * 2000) 0x15 $ods; $bytes += $end   # repetición idéntica
    $bytes += New-Pcs (90 * 3500) 0x00 0; $bytes += $end                                               # borrado
    $sup = Join-Path $testRoot 'Peli_sub_3_spa.sup'
    [IO.File]::WriteAllBytes($sup, [byte[]]$bytes)

    $cues = [HdzOcr.LectorPgs]::Leer($sup)
    Assert ($cues.Count -eq 1) "La repetición idéntica debe fusionarse en un solo subtítulo (salen $($cues.Count))."
    Assert ($cues[0].InicioMs -eq 1000 -and $cues[0].FinMs -eq 3500) "Tiempos incorrectos: $($cues[0].InicioMs)-$($cues[0].FinMs)."
    Assert ($cues[0].Imagen.Ancho -eq 4 -and $cues[0].Imagen.Alto -eq 2) "Tamaño de imagen incorrecto: $($cues[0].Imagen.Ancho)x$($cues[0].Imagen.Alto)."
    $px = $cues[0].Imagen.Rgba
    Assert ($px[3] -eq 255 -and $px[0] -ge 230) 'El primer píxel debería ser blanco opaco (Y=235, rango de vídeo).'
    Assert ($px[4 * 4 + 3] -eq 0) 'El primer píxel de la segunda fila debería ser transparente.'

    # --- 2. PNG -------------------------------------------------------------------
    $w = 0; $h = 0
    $png = [HdzOcr.Png]::ParaOcr($cues[0].Imagen, [ref]$w, [ref]$h)
    Assert ($png[0] -eq 137 -and $png[1] -eq 80 -and $png[2] -eq 78 -and $png[3] -eq 71) 'Firma PNG incorrecta.'
    Assert ($w -eq 36 -and $h -eq 34) "El PNG debe llevar 16 px de margen ($w x $h)."

    # --- 3. Filas: palabras intercaladas de dos líneas -----------------------------
    $pal = [System.Collections.Generic.List[HdzOcr.Ocr+Palabra]]::new()
    foreach ($p in @(@('improvisados', .28, .27), @('ante', .30, .71), @('y', .60, .27), @('sus', .48, .71), @('creados', .80, .27), @('ojos.', .66, .71))) {
        $o = [HdzOcr.Ocr+Palabra]::new(); $o.Texto = $p[0]; $o.Cx = $p[1]; $o.Cy = $p[2]; $o.Alto = .33; $pal.Add($o)
    }
    $txt = [HdzOcr.Ocr]::Filas($pal)
    Assert ($txt -eq "improvisados y creados`nante sus ojos.") "Orden de lectura incorrecto: '$txt'."

    # --- 4. Retoques ------------------------------------------------------------------
    Assert ([HdzOcr.Ocr]::Pulir("-`nHola.`n-`nAdiós.") -eq "- Hola.`n- Adiós.") 'Guiones sueltos sin unir.'
    Assert ([HdzOcr.Ocr]::Pulir("Espera`n...") -eq 'Espera ...') 'Puntos suspensivos sin unir a la línea anterior.'

    # --- 5. Idiomas para Lens ---------------------------------------------------------
    foreach ($par in @(@('spa', 'es'), @('eng', 'en'), @('fre', 'fr'), @('ger', 'de'), @('es-419', 'es'), @('und', 'en'), @('jpn', 'ja'), @('pt-BR', 'pt'))) {
        $r = Get-HdzOcrIdioma $par[0]
        Assert ($r -eq $par[1]) "Idioma $($par[0]) -> $r (se esperaba $($par[1]))."
    }

    # --- 6. SRT -------------------------------------------------------------------------
    $cues[0].Texto = "Primera línea`nSegunda"
    $srt = Join-Path $testRoot 'Peli_sub_3_spa.srt'
    $n = [HdzOcr.Ocr]::EscribirSrt($cues, $srt)
    $contenido = [IO.File]::ReadAllText($srt)
    Assert ($n -eq 1) 'El SRT debería tener un subtítulo.'
    Assert ($contenido -eq "1`r`n00:00:01,000 --> 00:00:03,500`r`nPrimera línea`r`nSegunda`r`n`r`n") "SRT inesperado: $contenido"
    $b = [IO.File]::ReadAllBytes($srt)
    Assert ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) 'El SRT debe ir en UTF-8 con BOM.'

    # --- 7. VobSub sintético (.idx + .sub con un SPU en un paquete MPEG-PS) ----------------
    # Imagen 4x2 entrelazada: fila superior 4 px color 1; inferior 2 px transparentes + 2 color 1.
    $spu = [byte[]]@(0, 36, 0, 6, 0x11, 0x89) +
        [byte[]]@(0, 0, 0, 30, 0x03, 0x00, 0x10, 0x04, 0x00, 0xF0, 0x05, 0x06, 0x40, 0x67, 0x38, 0x43, 0x85, 0x06, 0, 4, 0, 5, 0x01, 0xFF) +
        [byte[]]@(0, 220, 0, 30, 0x02, 0xFF)   # fin: 220 x 1024/90000 s = 2503 ms
    Assert ($spu.Length -eq 36) "SPU de prueba mal montado ($($spu.Length) bytes)."
    $pack = [byte[]]@(0, 0, 1, 0xBA, 0x44, 0, 4, 0, 4, 1, 1, 0x89, 0xC3, 0xF8)
    $pes = [byte[]]@(0, 0, 1, 0xBD, 0, 40, 0x81, 0x00, 0x00, 0x20) + $spu
    $vobSub = Join-Path $testRoot 'Peli_sub_7_eng.sub'
    [IO.File]::WriteAllBytes($vobSub, [byte[]]($pack + $pes))
    [IO.File]::WriteAllText([IO.Path]::ChangeExtension($vobSub, '.idx'), "# VobSub index file, v7 (do not modify this line!)`nsize: 720x576`npalette: 000000, f0f0f0, cccccc, 999999, 3333fa, 1111bb, fa3333, bb1111, 33fa33, 11bb11, fafa33, bbbb11, fa33fa, bb11bb, 33fafa, 11bbbb`n`nid: en, index: 0`ntimestamp: 00:00:01:000, filepos: 000000000`n")
    $vc = [HdzOcr.LectorVobSub]::Leer([IO.Path]::ChangeExtension($vobSub, '.idx'))
    Assert ($vc.Count -eq 1) "VobSub: se esperaba 1 subtítulo (salen $($vc.Count))."
    Assert ($vc[0].InicioMs -eq 1000 -and $vc[0].FinMs -eq 3503) "VobSub: tiempos $($vc[0].InicioMs)-$($vc[0].FinMs)."
    Assert ($vc[0].Imagen.Ancho -eq 4 -and $vc[0].Imagen.Alto -eq 2) "VobSub: imagen $($vc[0].Imagen.Ancho)x$($vc[0].Imagen.Alto)."
    $vp = $vc[0].Imagen.Rgba
    Assert ($vp[3] -eq 255 -and $vp[0] -eq 0xF0) 'VobSub: el primer píxel debería ser el color 1 de la paleta, opaco.'
    Assert ($vp[4 * 4 + 3] -eq 0 -and $vp[6 * 4 + 3] -eq 255) 'VobSub: la fila inferior (campo impar) está mal decodificada.'

    # --- 8. Guiones de diálogo vistos en la imagen y letras cirílicas ------------------------
    $g = [HdzOcr.Imagen]::new(60, 50)
    function Set-Claro($img, $x0, $x1, $y0, $y1) { for ($y = $y0; $y -le $y1; $y++) { for ($x = $x0; $x -le $x1; $x++) { $q = ($y * $img.Ancho + $x) * 4; $img.Rgba[$q] = 240; $img.Rgba[$q + 1] = 240; $img.Rgba[$q + 2] = 240; $img.Rgba[$q + 3] = 255 } } }
    Set-Claro $g 0 7 10 13; Set-Claro $g 12 59 2 21      # fila 1: guion (8x4 a media altura) + texto
    Set-Claro $g 0 3 30 49; Set-Claro $g 12 59 30 49     # fila 2: palo vertical (no es guion) + texto
    $filas = @([HdzOcr.Guiones]::Detectar($g))
    Assert ($filas.Count -eq 2 -and $filas[0] -and -not $filas[1]) "Detección de guiones: $($filas -join ',')."
    Assert ([HdzOcr.Guiones]::Ajustar("Where is it?`nThis way.", $g, 'en') -eq "- Where is it?`nThis way.") 'No se añadió el guion visto en la imagen.'
    Assert ([HdzOcr.Guiones]::Ajustar("Una sola línea", $g, 'es') -eq 'Una sola línea') 'Con distinto número de filas no debe tocarse el texto.'
    Assert ([HdzOcr.Ocr]::Pulir("-Hello`n- Hi", 'en') -eq "- Hello`n- Hi") 'Guion de diálogo en inglés: con espacio.'
    Assert ([HdzOcr.Ocr]::Pulir("- Hola`n-Adiós", 'es') -eq "-Hola`n-Adiós") 'Guion de diálogo en castellano: pegado.'
    Assert ([HdzOcr.Ocr]::Pulir("a c$([char]0x43E)$([char]0x440)", 'en') -eq 'a cop') 'Letras cirílicas en un texto inglés sin corregir.'
    Assert ([HdzOcr.Ocr]::Pulir("$([char]0x434)$([char]0x430)", 'ru') -eq "$([char]0x434)$([char]0x430)") 'En ruso no deben tocarse las letras cirílicas.'

    # --- 8b. Idioma de una pista sin idioma, deducido del texto leído -----------------------
    $es = @(1..6 | ForEach-Object { '¿Qué estás haciendo aquí?', 'Vamos, que no tengo todo el día.', 'Pero eso es lo que quiero para los dos.', 'Gracias, yo también lo creo.' })
    $en = @(1..6 | ForEach-Object { "What are you doing here?", "Come on, I don't have all day.", "It's just what I want for the two of us.", "Thanks, I know that." })
    Assert ((Get-HdzIdiomaTextoOcr $es) -eq 'spa') "Texto en castellano no detectado: '$(Get-HdzIdiomaTextoOcr $es)'."
    Assert ((Get-HdzIdiomaTextoOcr $en) -eq 'eng') "Texto en inglés no detectado: '$(Get-HdzIdiomaTextoOcr $en)'."
    Assert ((Get-HdzIdiomaTextoOcr @('WINNIE THE POOH', 'Hola')) -eq '') 'Con muy poco texto no debe decidirse el idioma.'

    # --- 9. Sin conexión: termina con error, sin SRT y sin quedarse reintentando -----------
    $endpointReal = [HdzOcr.ClienteLens]::Endpoint
    try {
        [HdzOcr.ClienteLens]::Endpoint = 'http://127.0.0.1:9/'   # puerto cerrado: conexión rechazada
        Remove-Item -LiteralPath $srt -Force
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Convert-HdzSupASrt -Sup $sup -Motor LENS_SHARP
        Assert (-not $r.Srt -and -not (Test-Path -LiteralPath $srt)) 'Sin conexión no debe escribirse ningún SRT.'
        Assert ($r.Error -and $r.Fallidos -eq 1) "Sin conexión debe informar del fallo (Error='$($r.Error)', Fallidos=$($r.Fallidos))."
        Assert ($sw.Elapsed.TotalSeconds -lt 30) "El OCR sin conexión tardó demasiado: $($sw.Elapsed.TotalSeconds) s."
    } finally { [HdzOcr.ClienteLens]::Endpoint = $endpointReal }

    Write-Host 'Test-Ocr: OK'
} finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
