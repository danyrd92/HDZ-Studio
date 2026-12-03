# HDZ-Ocr.ps1 — OCR de subtítulos PGS (.sup) a SRT sin programas externos de edición.
#
# Dos motores, ambos con Google Lens (el mismo servicio que usa Chrome):
#   LENS_SHARP       Cliente propio en C# que habla directamente con el endpoint de Lens
#                    (protobuf por HTTPS). No necesita nada instalado.
#   LENS_STANDALONE  El ejecutable libre «chrome-lens.exe» de timminator/Chrome-Lens-OCR (MIT).
#                    Se descarga la primera vez a %LOCALAPPDATA%\HD ZERO Studio\ocr y se verifica
#                    su SHA-256 antes de usarlo.
#
# El lector de PGS, el codificador PNG y el cliente Lens están escritos para HDZ (no dependen de
# Subtitle Edit). El protocolo de Lens es el que documenta el proyecto MIT chrome-lens-py.
#
# Uso desde PowerShell:
#   . .\HDZ-Ocr.ps1
#   Convert-HdzSupASrt -Sup 'peli_sub_4_spa.sup' -Motor LENS_SHARP          # -> peli_sub_4_spa.srt
#
# Las imágenes de los subtítulos se envían a Google: hace falta conexión a internet.

$script:HdzOcrLensUrl    = 'https://github.com/timminator/Chrome-Lens-OCR/releases/download/v3.4.0/Chrome-Lens-OCR-v3.4.0.7z'
$script:HdzOcrLensSha256 = '201685C3A3857515360174AB1E470C0F6D1E35FD90ECE76DEB74C277D17DF085'
$script:HdzOcrLensCarpeta = 'Chrome-Lens-OCR-v3.4.0'

$script:HdzOcrCSharp = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace HdzOcr
{
    // ------------------------------------------------------------------ imagen RGBA
    public sealed class Imagen
    {
        public int Ancho, Alto;
        public byte[] Rgba; // 4 bytes por píxel
        public Imagen(int w, int h) { Ancho = w; Alto = h; Rgba = new byte[w * h * 4]; }
    }

    public sealed class Cue
    {
        public int Numero;
        public long InicioMs, FinMs;
        public bool Forzado;
        public Imagen Imagen;
        public string Texto = "";
        public bool Fallo;
        internal ulong Huella;
    }

    // ------------------------------------------------------------------ lector PGS (.sup)
    public static class LectorPgs
    {
        sealed class Objeto { public int Ancho, Alto; public MemoryStream Datos = new MemoryStream(); public int Restante; }
        sealed class Composicion { public int Id, X, Y; public bool Forzado, Recortado; public int Cx, Cy, Cw, Ch; }

        static int U16(byte[] b, int p) { return (b[p] << 8) | b[p + 1]; }

        public static List<Cue> Leer(string ruta)
        {
            byte[] d = File.ReadAllBytes(ruta);
            var paletas = new Dictionary<int, uint[]>();
            var objetos = new Dictionary<int, Objeto>();
            var cues = new List<Cue>();
            Cue abierto = null;
            long ptsPcs = 0; int paletaPcs = 0; var comps = new List<Composicion>(); bool hayPcs = false;
            int p = 0;
            while (p + 13 <= d.Length)
            {
                if (d[p] != 0x50 || d[p + 1] != 0x47) { p++; continue; } // "PG"; resincroniza si hay basura
                long pts = ((long)d[p + 2] << 24) | ((long)d[p + 3] << 16) | ((long)d[p + 4] << 8) | d[p + 5];
                int tipo = d[p + 10];
                int tam = U16(d, p + 11);
                int s = p + 13;
                if (s + tam > d.Length) break;
                switch (tipo)
                {
                    case 0x16: // PCS
                    {
                        hayPcs = true; ptsPcs = pts;
                        int estado = d[s + 7];
                        paletaPcs = d[s + 9];
                        int n = d[s + 10];
                        if ((estado & 0x80) != 0) { objetos.Clear(); paletas.Clear(); }
                        comps = new List<Composicion>();
                        int q = s + 11;
                        for (int i = 0; i < n && q + 8 <= s + tam; i++)
                        {
                            var c = new Composicion { Id = U16(d, q), X = U16(d, q + 4), Y = U16(d, q + 6) };
                            int fl = d[q + 3];
                            c.Forzado = (fl & 0x40) != 0; c.Recortado = (fl & 0x80) != 0;
                            q += 8;
                            if (c.Recortado && q + 8 <= s + tam) { c.Cx = U16(d, q); c.Cy = U16(d, q + 2); c.Cw = U16(d, q + 4); c.Ch = U16(d, q + 6); q += 8; }
                            comps.Add(c);
                        }
                        break;
                    }
                    case 0x14: // PDS
                    {
                        int id = d[s];
                        uint[] pal;
                        if (!paletas.TryGetValue(id, out pal)) { pal = new uint[256]; paletas[id] = pal; }
                        for (int q = s + 2; q + 5 <= s + tam; q += 5)
                            pal[d[q]] = YCbCrARgba(d[q + 1], d[q + 3], d[q + 2], d[q + 4]);
                        break;
                    }
                    case 0x15: // ODS
                    {
                        int id = U16(d, s);
                        int sec = d[s + 3];
                        if ((sec & 0x80) != 0)
                        {
                            var o = new Objeto();
                            int largo = (d[s + 4] << 16) | (d[s + 5] << 8) | d[s + 6];
                            o.Ancho = U16(d, s + 7); o.Alto = U16(d, s + 9);
                            o.Restante = largo - 4;
                            int cuantos = Math.Min(tam - 11, o.Restante);
                            o.Datos.Write(d, s + 11, cuantos); o.Restante -= cuantos;
                            objetos[id] = o;
                        }
                        else
                        {
                            Objeto o;
                            if (objetos.TryGetValue(id, out o)) { int cuantos = Math.Min(tam - 4, Math.Max(0, o.Restante)); o.Datos.Write(d, s + 4, cuantos); o.Restante -= cuantos; }
                        }
                        break;
                    }
                    case 0x80: // END: cierra el conjunto
                    {
                        if (!hayPcs) break;
                        hayPcs = false;
                        long ms = ptsPcs / 90;
                        if (abierto != null) { abierto.FinMs = ms; cues.Add(abierto); abierto = null; }
                        if (comps.Count > 0)
                        {
                            uint[] pal;
                            if (!paletas.TryGetValue(paletaPcs, out pal)) pal = new uint[256];
                            var img = Componer(comps, objetos, pal);
                            if (img != null) abierto = new Cue { InicioMs = ms, FinMs = -1, Forzado = comps.Any(c => c.Forzado), Imagen = img, Huella = Huella(img) };
                        }
                        break;
                    }
                }
                p = s + tam;
            }
            if (abierto != null) { abierto.FinMs = abierto.InicioMs + 3000; cues.Add(abierto); }
            return Consolidar(cues);
        }

        // Fusiona repeticiones (misma imagen pegada a la anterior), quita duraciones nulas y numera.
        internal static List<Cue> Consolidar(List<Cue> cues)
        {
            var res = new List<Cue>();
            foreach (var c in cues)
            {
                var ult = res.Count > 0 ? res[res.Count - 1] : null;
                if (ult != null && ult.Huella == c.Huella && Math.Abs(c.InicioMs - ult.FinMs) <= 50) { ult.FinMs = c.FinMs; continue; }
                if (c.FinMs - c.InicioMs < 1) continue;
                res.Add(c);
            }
            for (int i = 0; i < res.Count; i++) res[i].Numero = i + 1;
            return res;
        }

        static uint YCbCrARgba(int y, int cb, int cr, int a)
        {
            double Y = y, Cb = cb - 128, Cr = cr - 128;
            int r = Sat(Y + 1.402 * Cr), g = Sat(Y - 0.344136 * Cb - 0.714136 * Cr), b = Sat(Y + 1.772 * Cb);
            return (uint)((r << 24) | (g << 16) | (b << 8) | a);
        }
        static int Sat(double v) { return v < 0 ? 0 : v > 255 ? 255 : (int)(v + 0.5); }

        // Decodifica los objetos y los apila uno debajo de otro (de arriba abajo), recortados
        // a su zona visible: el OCR lee mejor un bloque compacto que el fotograma entero.
        static Imagen Componer(List<Composicion> comps, Dictionary<int, Objeto> objetos, uint[] pal)
        {
            var partes = new List<Imagen>();
            foreach (var c in comps.OrderBy(c => c.Y).ThenBy(c => c.X))
            {
                Objeto o;
                if (!objetos.TryGetValue(c.Id, out o) || o.Ancho <= 0 || o.Alto <= 0) continue;
                var img = Rle(o, pal);
                if (c.Recortado && c.Cw > 0 && c.Ch > 0) img = Recortar(img, c.Cx, c.Cy, c.Cw, c.Ch);
                img = RecortarTransparente(img);
                if (img != null) partes.Add(img);
            }
            if (partes.Count == 0) return null;
            if (partes.Count == 1) return partes[0];
            const int sep = 12;
            int w = partes.Max(x => x.Ancho), h = partes.Sum(x => x.Alto) + sep * (partes.Count - 1);
            var res = new Imagen(w, h);
            int y0 = 0;
            foreach (var pt in partes)
            {
                int x0 = (w - pt.Ancho) / 2;
                for (int y = 0; y < pt.Alto; y++) Buffer.BlockCopy(pt.Rgba, y * pt.Ancho * 4, res.Rgba, ((y0 + y) * w + x0) * 4, pt.Ancho * 4);
                y0 += pt.Alto + sep;
            }
            return res;
        }

        static Imagen Rle(Objeto o, uint[] pal)
        {
            var img = new Imagen(o.Ancho, o.Alto);
            byte[] b = o.Datos.ToArray();
            int i = 0, x = 0, y = 0;
            while (i < b.Length && y < o.Alto)
            {
                int color, n;
                int v = b[i++];
                if (v != 0) { color = v; n = 1; }
                else
                {
                    if (i >= b.Length) break;
                    int f = b[i++];
                    if (f == 0) { x = 0; y++; continue; }
                    int bits = f & 0xC0;
                    n = f & 0x3F;
                    if ((bits & 0x40) != 0) { if (i >= b.Length) break; n = (n << 8) | b[i++]; }
                    if ((bits & 0x80) != 0) { if (i >= b.Length) break; color = b[i++]; } else color = 0;
                }
                uint rgba = pal[color];
                for (int k = 0; k < n && x < o.Ancho; k++, x++)
                {
                    int q = (y * o.Ancho + x) * 4;
                    img.Rgba[q] = (byte)(rgba >> 24); img.Rgba[q + 1] = (byte)(rgba >> 16); img.Rgba[q + 2] = (byte)(rgba >> 8); img.Rgba[q + 3] = (byte)rgba;
                }
            }
            return img;
        }

        static Imagen Recortar(Imagen s, int cx, int cy, int cw, int ch)
        {
            cx = Math.Max(0, Math.Min(cx, s.Ancho)); cy = Math.Max(0, Math.Min(cy, s.Alto));
            cw = Math.Min(cw, s.Ancho - cx); ch = Math.Min(ch, s.Alto - cy);
            if (cw <= 0 || ch <= 0) return s;
            var r = new Imagen(cw, ch);
            for (int y = 0; y < ch; y++) Buffer.BlockCopy(s.Rgba, ((cy + y) * s.Ancho + cx) * 4, r.Rgba, y * cw * 4, cw * 4);
            return r;
        }

        internal static Imagen RecortarTransparente(Imagen s)
        {
            int x0 = s.Ancho, y0 = s.Alto, x1 = -1, y1 = -1;
            for (int y = 0; y < s.Alto; y++)
                for (int x = 0; x < s.Ancho; x++)
                    if (s.Rgba[(y * s.Ancho + x) * 4 + 3] > 16) { if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; }
            if (x1 < 0) return null;
            return Recortar(s, x0, y0, x1 - x0 + 1, y1 - y0 + 1);
        }

        internal static ulong Huella(Imagen img)
        {
            ulong h = 14695981039346656037UL;
            h = (h ^ (ulong)img.Ancho) * 1099511628211UL; h = (h ^ (ulong)img.Alto) * 1099511628211UL;
            foreach (byte x in img.Rgba) h = (h ^ x) * 1099511628211UL;
            return h;
        }
    }

    // ------------------------------------------------------------------ lector VobSub (.idx + .sub)
    // El .idx (texto) trae tamaño, paleta de 16 colores y, por subtítulo, su tiempo y la posición
    // en el .sub. El .sub es un flujo MPEG-PS: cada subtítulo es un paquete SPU (DVD) repartido
    // en uno o varios PES privados (0xBD), con su imagen RLE entrelazada y sus órdenes de control.
    public static class LectorVobSub
    {
        sealed class Entrada { public long Ms; public long Pos; }

        public static List<Cue> Leer(string ruta)
        {
            string idx = Path.ChangeExtension(ruta, ".idx"), sub = Path.ChangeExtension(ruta, ".sub");
            if (!File.Exists(idx)) throw new FileNotFoundException("Falta el índice VobSub", idx);
            if (!File.Exists(sub)) throw new FileNotFoundException("Falta el archivo VobSub .sub", sub);
            var paleta = new uint[16];
            for (int i = 0; i < 16; i++) paleta[i] = 0xFFFFFF;
            var entradas = new List<Entrada>();
            long retraso = 0; bool primerId = false, otroId = false;
            var rxTiempo = new Regex(@"^timestamp:\s*(-)?(\d+):(\d+):(\d+):(\d+),\s*filepos:\s*([0-9a-fA-F]+)");
            var rxRetraso = new Regex(@"^delay:\s*(-)?(\d+):(\d+):(\d+):(\d+)");
            foreach (var linea0 in File.ReadAllLines(idx))
            {
                var linea = linea0.Trim();
                if (linea.StartsWith("palette:", StringComparison.OrdinalIgnoreCase))
                {
                    var cols = linea.Substring(8).Split(',');
                    for (int i = 0; i < cols.Length && i < 16; i++)
                    {
                        uint v; if (uint.TryParse(cols[i].Trim(), System.Globalization.NumberStyles.HexNumber, null, out v)) paleta[i] = v & 0xFFFFFF;
                    }
                }
                else if (linea.StartsWith("id:", StringComparison.OrdinalIgnoreCase)) { if (primerId) otroId = true; primerId = true; }
                else if (otroId) continue; // solo la primera pista del índice (mkvextract escribe una)
                else if (linea.StartsWith("delay:", StringComparison.OrdinalIgnoreCase))
                {
                    var m = rxRetraso.Match(linea);
                    if (m.Success) retraso += (m.Groups[1].Success ? -1 : 1) * Ms(m);
                }
                else if (linea.StartsWith("timestamp:", StringComparison.OrdinalIgnoreCase))
                {
                    var m = rxTiempo.Match(linea);
                    if (m.Success)
                        entradas.Add(new Entrada { Ms = (m.Groups[1].Success ? -1 : 1) * Ms(m) + retraso, Pos = Convert.ToInt64(m.Groups[6].Value, 16) });
                }
            }

            byte[] d = File.ReadAllBytes(sub);
            var cues = new List<Cue>();
            for (int i = 0; i < entradas.Count; i++)
            {
                var e = entradas[i];
                byte[] spu = LeerSpu(d, e.Pos);
                if (spu == null) continue;
                Cue c = DecodificarSpu(spu, paleta, e.Ms);
                if (c == null) continue;
                long siguiente = i + 1 < entradas.Count ? entradas[i + 1].Ms : long.MaxValue;
                if (c.FinMs < 0 || c.FinMs > siguiente) c.FinMs = siguiente == long.MaxValue ? c.InicioMs + 3000 : siguiente;
                cues.Add(c);
            }
            return LectorPgs.Consolidar(cues);
        }

        static long Ms(Match m)
        {
            return ((long.Parse(m.Groups[2].Value) * 60 + long.Parse(m.Groups[3].Value)) * 60 + long.Parse(m.Groups[4].Value)) * 1000 + long.Parse(m.Groups[5].Value);
        }

        // Junta los trozos del SPU que empieza en "pos" recorriendo los paquetes MPEG-PS.
        static byte[] LeerSpu(byte[] d, long pos)
        {
            int p = (int)pos; int idSub = -1; int total = -1;
            var ms = new MemoryStream();
            while (p + 6 <= d.Length && (total < 0 || ms.Length < total))
            {
                if (d[p] != 0 || d[p + 1] != 0 || d[p + 2] != 1) { p++; continue; }
                int codigo = d[p + 3];
                if (codigo == 0xBA)
                {
                    if ((d[p + 4] & 0xC0) == 0x40) p += 14 + (d[p + 13] & 7); else p += 12; // MPEG-2 / MPEG-1
                    continue;
                }
                if (codigo == 0xB9) break; // fin de programa
                int largo = (d[p + 4] << 8) | d[p + 5];
                int fin = p + 6 + largo;
                if (fin > d.Length) break;
                if (codigo == 0xBD)
                {
                    int q = p + 6;
                    if ((d[q] & 0xC0) == 0x80) q += 3 + d[q + 2];           // cabecera PES MPEG-2
                    else { while (q < fin && d[q] == 0xFF) q++; if ((d[q] & 0xC0) == 0x40) q += 2; if ((d[q] & 0xF0) == 0x20) q += 5; else if ((d[q] & 0xF0) == 0x30) q += 10; else q++; }
                    if (q < fin)
                    {
                        int sid = d[q];
                        if (idSub < 0) idSub = sid;
                        if (sid == idSub)
                        {
                            ms.Write(d, q + 1, fin - q - 1);
                            if (total < 0 && ms.Length >= 2) { var b = ms.GetBuffer(); total = (b[0] << 8) | b[1]; }
                        }
                    }
                }
                p = fin;
            }
            if (total <= 4 || ms.Length < total) return null;
            var r = new byte[total]; Buffer.BlockCopy(ms.GetBuffer(), 0, r, 0, total);
            return r;
        }

        static Cue DecodificarSpu(byte[] s, uint[] paleta, long inicioMs)
        {
            int ctrl = (s[2] << 8) | s[3];
            int[] col = { 0, 1, 2, 3 }; int[] alfa = { 0, 15, 15, 15 };
            int x1 = 0, x2 = -1, y1 = 0, y2 = -1, offTop = -1, offBot = -1;
            long ini = -1, fin = -1; bool forzado = false;
            int seq = ctrl, vueltas = 0;
            while (seq + 4 <= s.Length && vueltas++ < 64)
            {
                long retraso = ((s[seq] << 8) | s[seq + 1]) * 1024L / 90; // unidades de 1024/90000 s
                int siguiente = (s[seq + 2] << 8) | s[seq + 3];
                int p = seq + 4;
                while (p < s.Length)
                {
                    int cmd = s[p++];
                    if (cmd == 0xFF) break;
                    else if (cmd == 0x00) { forzado = true; if (ini < 0) ini = retraso; }
                    else if (cmd == 0x01) { if (ini < 0) ini = retraso; }
                    else if (cmd == 0x02) { fin = retraso; }
                    else if (cmd == 0x03 && p + 2 <= s.Length) { col[3] = s[p] >> 4; col[2] = s[p] & 15; col[1] = s[p + 1] >> 4; col[0] = s[p + 1] & 15; p += 2; }
                    else if (cmd == 0x04 && p + 2 <= s.Length) { alfa[3] = s[p] >> 4; alfa[2] = s[p] & 15; alfa[1] = s[p + 1] >> 4; alfa[0] = s[p + 1] & 15; p += 2; }
                    else if (cmd == 0x05 && p + 6 <= s.Length)
                    {
                        x1 = (s[p] << 4) | (s[p + 1] >> 4); x2 = ((s[p + 1] & 15) << 8) | s[p + 2];
                        y1 = (s[p + 3] << 4) | (s[p + 4] >> 4); y2 = ((s[p + 4] & 15) << 8) | s[p + 5]; p += 6;
                    }
                    else if (cmd == 0x06 && p + 4 <= s.Length) { offTop = (s[p] << 8) | s[p + 1]; offBot = (s[p + 2] << 8) | s[p + 3]; p += 4; }
                    else if (cmd == 0x07 && p + 2 <= s.Length) { p += (s[p] << 8) | s[p + 1]; } // cambio de color por zonas: se ignora
                    else break; // orden desconocida: no se puede seguir leyendo esta secuencia
                }
                if (siguiente == seq || siguiente <= 0 || siguiente >= s.Length) break;
                seq = siguiente;
            }
            int w = x2 - x1 + 1, h = y2 - y1 + 1;
            if (w <= 0 || h <= 0 || w > 4096 || h > 4096 || offTop < 0 || offBot < 0) return null;
            var img = new Imagen(w, h);
            var rgba = new uint[4];
            for (int i = 0; i < 4; i++)
            {
                uint rgb = paleta[col[i] & 15];
                rgba[i] = (rgb << 8) | (uint)(alfa[i] * 17);
            }
            Campo(s, offTop, 0, img, rgba);
            Campo(s, offBot, 1, img, rgba);
            var recortada = LectorPgs.RecortarTransparente(img);
            if (recortada == null) return null;
            return new Cue
            {
                InicioMs = inicioMs + Math.Max(0, ini), FinMs = fin >= 0 ? inicioMs + fin : -1,
                Forzado = forzado, Imagen = recortada, Huella = LectorPgs.Huella(recortada)
            };
        }

        // RLE por nibbles de un campo (filas pares o impares). Cada código: 1 a 4 nibbles,
        // longitud = código >> 2 y color = código & 3; longitud 0 = hasta el final de la fila.
        static void Campo(byte[] s, int offset, int primeraFila, Imagen img, uint[] rgba)
        {
            int nib = offset * 2, limite = s.Length * 2;
            Func<int> leer = () => { if (nib >= limite) return -1; int b = s[nib >> 1]; int v = (nib & 1) == 0 ? b >> 4 : b & 15; nib++; return v; };
            for (int y = primeraFila; y < img.Alto; y += 2)
            {
                int x = 0;
                while (x < img.Ancho)
                {
                    int v = leer(); if (v < 0) return;
                    if (v < 0x4) { v = (v << 4) | leer(); if (v < 0x10) { v = (v << 4) | leer(); if (v < 0x40) v = (v << 4) | leer(); } }
                    int n = v >> 2, color = v & 3;
                    if (n == 0) n = img.Ancho - x;
                    uint c = rgba[color];
                    for (int k = 0; k < n && x < img.Ancho; k++, x++)
                    {
                        int q = (y * img.Ancho + x) * 4;
                        img.Rgba[q] = (byte)(c >> 24); img.Rgba[q + 1] = (byte)(c >> 16); img.Rgba[q + 2] = (byte)(c >> 8); img.Rgba[q + 3] = (byte)c;
                    }
                }
                if ((nib & 1) != 0) nib++; // cada fila empieza en byte entero
            }
        }
    }
    // ------------------------------------------------------------------ PNG para el OCR
    public static class Png
    {
        static uint[] tabla;
        static uint Crc(byte[] b, int o, int n, uint c = 0xFFFFFFFF)
        {
            if (tabla == null)
            {
                var t = new uint[256];
                for (uint i = 0; i < 256; i++) { uint k = i; for (int j = 0; j < 8; j++) k = (k & 1) != 0 ? 0xEDB88320 ^ (k >> 1) : k >> 1; t[i] = k; }
                tabla = t;
            }
            for (int i = 0; i < n; i++) c = tabla[(c ^ b[o + i]) & 0xFF] ^ (c >> 8);
            return c;
        }
        static void Trozo(Stream s, string tipo, byte[] datos)
        {
            var bt = Encoding.ASCII.GetBytes(tipo);
            var buf = new byte[4 + datos.Length];
            Buffer.BlockCopy(bt, 0, buf, 0, 4); Buffer.BlockCopy(datos, 0, buf, 4, datos.Length);
            Be(s, (uint)datos.Length); s.Write(buf, 0, buf.Length); Be(s, Crc(buf, 0, buf.Length) ^ 0xFFFFFFFF);
        }
        static void Be(Stream s, uint v) { s.WriteByte((byte)(v >> 24)); s.WriteByte((byte)(v >> 16)); s.WriteByte((byte)(v >> 8)); s.WriteByte((byte)v); }

        // Texto claro sobre negro, con margen y como mucho 1200 px por lado (límite práctico de Lens).
        public static int Margen = 16;
        public static byte[] ParaOcr(Imagen img, out int ancho, out int alto)
        {
            int margen = Margen; const int maximo = 1200;
            double esc = Math.Min(1.0, Math.Min((double)(maximo - 2 * margen) / img.Ancho, (double)(maximo - 2 * margen) / img.Alto));
            int iw = Math.Max(1, (int)(img.Ancho * esc)), ih = Math.Max(1, (int)(img.Alto * esc));
            ancho = iw + 2 * margen; alto = ih + 2 * margen;
            var rgb = new byte[ancho * alto * 3];
            for (int y = 0; y < ih; y++)
            {
                int sy = Math.Min(img.Alto - 1, (int)(y / esc));
                for (int x = 0; x < iw; x++)
                {
                    int sx = Math.Min(img.Ancho - 1, (int)(x / esc));
                    int q = (sy * img.Ancho + sx) * 4, a = img.Rgba[q + 3];
                    int t = ((y + margen) * ancho + x + margen) * 3;
                    rgb[t] = (byte)(img.Rgba[q] * a / 255); rgb[t + 1] = (byte)(img.Rgba[q + 1] * a / 255); rgb[t + 2] = (byte)(img.Rgba[q + 2] * a / 255);
                }
            }
            using (var ms = new MemoryStream())
            {
                ms.Write(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }, 0, 8);
                var ihdr = new byte[13];
                ihdr[0] = (byte)(ancho >> 24); ihdr[1] = (byte)(ancho >> 16); ihdr[2] = (byte)(ancho >> 8); ihdr[3] = (byte)ancho;
                ihdr[4] = (byte)(alto >> 24); ihdr[5] = (byte)(alto >> 16); ihdr[6] = (byte)(alto >> 8); ihdr[7] = (byte)alto;
                ihdr[8] = 8; ihdr[9] = 2; // 8 bits, RGB
                Trozo(ms, "IHDR", ihdr);
                using (var z = new MemoryStream())
                {
                    using (var zs = new ZLibStream(z, CompressionLevel.Fastest, true))
                    {
                        for (int y = 0; y < alto; y++) { zs.WriteByte(0); zs.Write(rgb, y * ancho * 3, ancho * 3); }
                    }
                    Trozo(ms, "IDAT", z.ToArray());
                }
                Trozo(ms, "IEND", new byte[0]);
                return ms.ToArray();
            }
        }
    }

    // ------------------------------------------------------------------ protobuf mínimo
    sealed class PbW
    {
        readonly MemoryStream m = new MemoryStream();
        void V(ulong v) { while (v >= 0x80) { m.WriteByte((byte)(v | 0x80)); v >>= 7; } m.WriteByte((byte)v); }
        public PbW Varint(int campo, ulong v) { V((ulong)(campo << 3)); V(v); return this; }
        public PbW Bytes(int campo, byte[] b) { V((ulong)((campo << 3) | 2)); V((ulong)b.Length); m.Write(b, 0, b.Length); return this; }
        public PbW Str(int campo, string s) { return Bytes(campo, Encoding.UTF8.GetBytes(s)); }
        public PbW Msg(int campo, PbW w) { return Bytes(campo, w.ToArray()); }
        public byte[] ToArray() { return m.ToArray(); }
    }

    struct PbCampo { public int Num, Tipo; public ulong Valor; public byte[] Datos; public uint F32; }

    static class PbR
    {
        public static IEnumerable<PbCampo> Campos(byte[] b)
        {
            int p = 0;
            while (p < b.Length)
            {
                ulong tag = Var(b, ref p);
                var c = new PbCampo { Num = (int)(tag >> 3), Tipo = (int)(tag & 7) };
                switch (c.Tipo)
                {
                    case 0: c.Valor = Var(b, ref p); break;
                    case 1: p += 8; break;
                    case 2: { int n = (int)Var(b, ref p); if (n < 0 || p + n > b.Length) yield break; c.Datos = new byte[n]; Buffer.BlockCopy(b, p, c.Datos, 0, n); p += n; break; }
                    case 5: if (p + 4 > b.Length) yield break; c.F32 = BitConverter.ToUInt32(b, p); p += 4; break;
                    default: yield break;
                }
                yield return c;
            }
        }
        static ulong Var(byte[] b, ref int p)
        {
            ulong r = 0; int s = 0;
            while (p < b.Length) { byte x = b[p++]; r |= (ulong)(x & 0x7F) << s; if ((x & 0x80) == 0) break; s += 7; if (s > 63) break; }
            return r;
        }
        public static float Float(PbCampo c) { return BitConverter.ToSingle(BitConverter.GetBytes(c.F32), 0); }
    }

    // ------------------------------------------------------------------ cliente Lens (motor Sharp)
    public class ErrorLens : Exception { public int Codigo; public ErrorLens(int codigo, string msg) : base(msg) { Codigo = codigo; } }

    public static class ClienteLens
    {
        public static string Endpoint = "https://lensfrontend-pa.googleapis.com/v1/crupload"; // los tests lo cambian
        const string ClaveApi = "AIzaSyDr2UxVnv_U85AbhhY8XSHSIavUW0DC-sY"; // clave pública de Chrome
        const string UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36";
        static readonly HttpClient http = new HttpClient(new HttpClientHandler { AutomaticDecompression = DecompressionMethods.All, UseCookies = true, CookieContainer = new CookieContainer() }) { Timeout = TimeSpan.FromSeconds(30) };
        static readonly Random azar = new Random();

        static byte[] Peticion(byte[] png, int w, int h, string idioma)
        {
            ulong id;
            lock (azar) id = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() * 1000000UL + (ulong)azar.Next(0, 1000000);
            var reqId = new PbW().Varint(1, id).Varint(2, 1).Varint(3, 1);
            var locale = new PbW().Str(1, idioma).Str(2, "US").Str(3, "America/New_York");
            var filtros = new PbW().Msg(1, new PbW().Varint(1, 7)); // AUTO_FILTER
            var cliente = new PbW().Msg(4, locale).Msg(17, filtros);
            var contexto = new PbW().Msg(3, reqId).Msg(4, cliente);
            var imagen = new PbW().Msg(1, new PbW().Bytes(1, png)).Msg(3, new PbW().Varint(1, (ulong)w).Varint(2, (ulong)h));
            var objetos = new PbW().Msg(1, contexto).Msg(3, imagen);
            return new PbW().Msg(1, objetos).ToArray();
        }

        sealed class Linea { public string Texto; public double Cx = 0.5, Cy = 0.5, Alto = 1; public bool Caja; }

        public static async Task<string> Reconocer(byte[] png, int w, int h, string idioma, CancellationToken ct)
        {
            using (var req = new HttpRequestMessage(HttpMethod.Post, Endpoint))
            {
                req.Content = new ByteArrayContent(Peticion(png, w, h, idioma));
                req.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/x-protobuf");
                req.Headers.TryAddWithoutValidation("X-Goog-Api-Key", ClaveApi);
                req.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                req.Headers.TryAddWithoutValidation("Accept", "*/*");
                req.Headers.TryAddWithoutValidation("Accept-Language", idioma + ",en;q=0.9");
                using (var resp = await http.SendAsync(req, ct).ConfigureAwait(false))
                {
                    var cuerpo = await resp.Content.ReadAsByteArrayAsync().ConfigureAwait(false);
                    if (!resp.IsSuccessStatusCode) throw new ErrorLens((int)resp.StatusCode, "Google Lens respondió " + (int)resp.StatusCode);
                    return Interpretar(cuerpo);
                }
            }
        }

        // Respuesta: 2 objects_response > 3 text > 1 text_layout > 1 paragraph > 2 line > (1 word, 2 geometry)
        static string Interpretar(byte[] b)
        {
            var lineas = new List<Linea>();
            var todas = new List<Ocr.Palabra>(); bool cajasCompletas = true;
            foreach (var top in PbR.Campos(b))
            {
                if (top.Num != 2 || top.Datos == null) continue;
                foreach (var t in PbR.Campos(top.Datos)) if (t.Num == 3 && t.Datos != null)
                foreach (var lay in PbR.Campos(t.Datos)) if (lay.Num == 1 && lay.Datos != null)
                foreach (var par in PbR.Campos(lay.Datos)) if (par.Num == 1 && par.Datos != null)
                foreach (var ln in PbR.Campos(par.Datos)) if (ln.Num == 2 && ln.Datos != null)
                {
                    var sb = new StringBuilder(); var l = new Linea();
                    var palabras = new List<KeyValuePair<string, string>>();
                    foreach (var x in PbR.Campos(ln.Datos))
                    {
                        if (x.Num == 1 && x.Datos != null)
                        {
                            string txt = "", sep = null; double[] caja = null;
                            foreach (var wf in PbR.Campos(x.Datos))
                            {
                                if (wf.Num == 2 && wf.Datos != null) txt = Encoding.UTF8.GetString(wf.Datos);
                                else if (wf.Num == 3 && wf.Datos != null) sep = Encoding.UTF8.GetString(wf.Datos);
                                else if (wf.Num == 4 && wf.Datos != null) caja = Caja(wf.Datos);
                            }
                            palabras.Add(new KeyValuePair<string, string>(txt, sep));
                            if (txt.Length > 0)
                            {
                                if (caja == null) cajasCompletas = false;
                                else todas.Add(new Ocr.Palabra { Texto = txt, Sep = sep ?? " ", Cx = caja[0], Cy = caja[1], Alto = caja[2] });
                            }
                        }
                        else if (x.Num == 2 && x.Datos != null)
                        {
                            var cl = Caja(x.Datos);
                            if (cl != null) { l.Cx = cl[0]; l.Cy = cl[1]; l.Alto = cl[2]; l.Caja = true; }
                        }
                    }
                    for (int i = 0; i < palabras.Count; i++)
                    {
                        sb.Append(palabras[i].Key);
                        if (palabras[i].Value != null) sb.Append(palabras[i].Value); else if (i < palabras.Count - 1) sb.Append(' ');
                    }
                    l.Texto = Regex.Replace(sb.ToString(), @"\s+", " ").Trim();
                    if (l.Texto.Length > 0) lineas.Add(l);
                }
            }
            // Con la posición de cada palabra se reconstruyen las filas igual que en el motor
            // Standalone; si Lens no la da, se ordenan sus propias líneas.
            if (cajasCompletas && todas.Count > 0) return Ocr.Filas(todas);
            return string.Join("\n", OrdenLectura(lineas));
        }

        // Geometría > caja normalizada: (centro x, centro y, alto), o null si no viene normalizada.
        static double[] Caja(byte[] geometria)
        {
            foreach (var g in PbR.Campos(geometria)) if (g.Num == 1 && g.Datos != null)
            {
                double cx = 0, cy = 0, hh = 0; int tipo = 0;
                foreach (var bb in PbR.Campos(g.Datos))
                {
                    if (bb.Tipo == 5 && bb.Num == 1) cx = PbR.Float(bb);
                    else if (bb.Tipo == 5 && bb.Num == 2) cy = PbR.Float(bb);
                    else if (bb.Tipo == 5 && bb.Num == 4) hh = PbR.Float(bb);
                    else if (bb.Num == 6 && bb.Tipo == 0) tipo = (int)bb.Valor;
                }
                if (tipo == 1) return new[] { cx, cy, hh };
            }
            return null;
        }

        // Lens a veces devuelve los trozos de un subtítulo de dos líneas intercalados. Con las
        // cajas se reagrupan en filas (centros verticales a menos de media altura de línea).
        static IEnumerable<string> OrdenLectura(List<Linea> lineas)
        {
            if (lineas.Count < 2 || lineas.Any(l => !l.Caja)) return lineas.Select(l => l.Texto);
            var filas = new List<List<Linea>>();
            foreach (var l in lineas.OrderBy(l => l.Cy))
            {
                var fila = filas.FirstOrDefault(f => Math.Abs(f[0].Cy - l.Cy) <= Math.Min(f[0].Alto, l.Alto) * 0.5);
                if (fila != null) fila.Add(l); else filas.Add(new List<Linea> { l });
            }
            return filas.Select(f => string.Join(" ", f.OrderBy(l => l.Cx).Select(l => l.Texto)));
        }
    }

    // ------------------------------------------------------------------ guiones de diálogo
    // Lens pierde a veces el guion inicial de una línea de diálogo. Se busca en la imagen: en cada
    // fila de texto, si lo primero es una barra corta, horizontal y a media altura, es un guion.
    // Solo se añade cuando el número de filas de la imagen coincide con el de líneas del texto.
    public static class Guiones
    {
        public static string Ajustar(string texto, Imagen img, string idioma)
        {
            if (img == null || string.IsNullOrEmpty(texto)) return texto;
            var lineas = texto.Split('\n');
            var filas = Detectar(img);
            if (filas.Count != lineas.Length || !filas.Any(x => x)) return texto;
            string guion = idioma == "es" ? "-" : "- ";
            for (int i = 0; i < lineas.Length; i++)
                if (filas[i] && !Regex.IsMatch(lineas[i], @"^[-–—]")) lineas[i] = guion + lineas[i];
            return string.Join("\n", lineas);
        }

        static bool Claro(Imagen img, int x, int y)
        {
            int q = (y * img.Ancho + x) * 4;
            if (img.Rgba[q + 3] < 128) return false;
            return img.Rgba[q] * 299 + img.Rgba[q + 1] * 587 + img.Rgba[q + 2] * 114 > 110000; // relleno claro, no el borde oscuro
        }

        public static List<bool> Detectar(Imagen img)
        {
            // Filas de texto: bandas horizontales con píxeles claros separadas por 2+ filas vacías.
            var hay = new bool[img.Alto];
            for (int y = 0; y < img.Alto; y++) for (int x = 0; x < img.Ancho; x++) if (Claro(img, x, y)) { hay[y] = true; break; }
            var bandas = new List<int[]>();
            int ini = -1, vacias = 0;
            for (int y = 0; y <= img.Alto; y++)
            {
                bool h = y < img.Alto && hay[y];
                if (h) { if (ini < 0) ini = y; vacias = 0; }
                else if (ini >= 0 && (++vacias >= 2 || y == img.Alto)) { bandas.Add(new[] { ini, y - vacias }); ini = -1; vacias = 0; }
            }
            if (bandas.Count == 0) return new List<bool>();
            int altoMax = bandas.Max(b => b[1] - b[0] + 1);
            bandas = bandas.Where(b => b[1] - b[0] + 1 >= altoMax * 0.4).ToList(); // fuera restos sueltos
            var res = new List<bool>();
            foreach (var b in bandas)
            {
                int y0 = b[0], y1 = b[1], alto = y1 - y0 + 1;
                Func<int, bool> col = x => { for (int y = y0; y <= y1; y++) if (Claro(img, x, y)) return true; return false; };
                int c0 = 0; while (c0 < img.Ancho && !col(c0)) c0++;
                int c1 = c0, hueco = 0;
                for (int x = c0 + 1; x < img.Ancho; x++) { if (col(x)) { c1 = x; hueco = 0; } else if (++hueco >= 2) break; }
                int top = int.MaxValue, bot = -1;
                for (int x = c0; x <= c1; x++) for (int y = y0; y <= y1; y++) if (Claro(img, x, y)) { if (y < top) top = y; if (y > bot) bot = y; }
                int w = c1 - c0 + 1, hh = bot - top + 1;
                double centro = ((top + bot) / 2.0 - y0) / alto;
                res.Add(bot >= 0 && hh <= alto * 0.3 && w * 10 >= hh * 14 && centro >= 0.3 && centro <= 0.75); // ancho >= 1,4 x alto: un punto es cuadrado
            }
            return res;
        }
    }

    // ------------------------------------------------------------------ trabajo por lotes
    public sealed class Trabajo
    {
        public List<Cue> Cues;
        public int Hechos, Fallidos, Total;
        public string Error = "";
        public Task Tarea;
        public CancellationTokenSource Cancelar = new CancellationTokenSource();
        public string Log { get { lock (log) return log.ToString(); } }
        internal readonly StringBuilder log = new StringBuilder();
        internal void Anotar(string s) { lock (log) log.AppendLine(s); }
    }

    public static class Ocr
    {
        // Motor Sharp: peticiones en paralelo (pocas, para no provocar límites de Google) con
        // reintentos ante cortes de red, 408, 429 y 5xx. Una imagen que no sale se marca como fallo.
        public static Trabajo IniciarSharp(List<Cue> cues, string idioma, int paralelo)
        {
            var t = new Trabajo { Cues = cues, Total = cues.Count };
            t.Tarea = Task.Run(async () =>
            {
                var sem = new SemaphoreSlim(Math.Max(1, paralelo));
                var tareas = cues.Select(async c =>
                {
                    await sem.WaitAsync(t.Cancelar.Token).ConfigureAwait(false);
                    try
                    {
                        int w, h; var png = Png.ParaOcr(c.Imagen, out w, out h);
                        for (int intento = 1; ; intento++)
                        {
                            try { c.Texto = Guiones.Ajustar(Pulir(await ClienteLens.Reconocer(png, w, h, idioma, t.Cancelar.Token).ConfigureAwait(false), idioma), c.Imagen, idioma); break; }
                            catch (Exception ex)
                            {
                                if (t.Cancelar.IsCancellationRequested) throw;
                                var el = ex as ErrorLens;
                                bool transitorio = el != null ? (el.Codigo == 408 || el.Codigo == 429 || el.Codigo >= 500) : (ex is HttpRequestException || ex is TaskCanceledException || ex is TimeoutException);
                                if (intento >= 4 || !transitorio)
                                {
                                    c.Fallo = true; int f = Interlocked.Increment(ref t.Fallidos); t.Anotar("#" + c.Numero + ": " + ex.Message);
                                    // Sin conexión o con Google bloqueando, seguir solo alarga la espera: a partir
                                    // de ese punto el SRT se descartaría igualmente (más del 10 % sin leer).
                                    if (f > Math.Max(10, t.Total / 10))
                                    {
                                        lock (t.log) { if (t.Error.Length == 0) t.Error = "Demasiadas imágenes sin leer (" + f + "); último error: " + ex.Message; }
                                        t.Cancelar.Cancel();
                                    }
                                    break;
                                }
                                int espera = (el != null && el.Codigo == 429) ? 5000 * intento : 1000 * intento;
                                await Task.Delay(espera, t.Cancelar.Token).ConfigureAwait(false);
                            }
                        }
                    }
                    finally { Interlocked.Increment(ref t.Hechos); sem.Release(); }
                }).ToList();
                try { await Task.WhenAll(tareas).ConfigureAwait(false); }
                catch (Exception ex) { lock (t.log) { if (t.Error.Length == 0) t.Error = ex.Message; } }
            });
            return t;
        }

        // Motor Standalone: chrome-lens.exe procesa una carpeta de PNG. Con --get-coords --oneline
        // escribe por imagen "- (n/N) Result for: archivo.png -" y una línea JSON con cada palabra
        // y su posición; las palabras se agrupan en filas como en el motor Sharp.
        public static Trabajo IniciarStandalone(List<Cue> cues, string exe, string idioma, string carpetaTemp)
        {
            var t = new Trabajo { Cues = cues, Total = cues.Count };
            t.Tarea = Task.Run(() =>
            {
                Directory.CreateDirectory(carpetaTemp);
                var porNombre = new Dictionary<string, Cue>(StringComparer.OrdinalIgnoreCase);
                foreach (var c in cues)
                {
                    int w, h; var png = Png.ParaOcr(c.Imagen, out w, out h);
                    string nombre = c.Numero.ToString("D6") + ".png";
                    File.WriteAllBytes(Path.Combine(carpetaTemp, nombre), png);
                    porNombre[nombre] = c;
                }
                var psi = new ProcessStartInfo(exe, "\"" + carpetaTemp + "\" " + idioma + " --get-coords --oneline")
                {
                    UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true,
                    StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
                    WorkingDirectory = Path.GetDirectoryName(exe)
                };
                psi.Environment["PYTHONIOENCODING"] = "utf-8"; psi.Environment["PYTHONUTF8"] = "1";
                var textos = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                string actual = null;
                var marca = new Regex(@"^- \(\d+/\d+\) Result for: (.*) -\s*$");
                using (var pr = new Process { StartInfo = psi })
                {
                    pr.ErrorDataReceived += (s, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) t.Anotar("stderr: " + e.Data); };
                    pr.Start();
                    pr.BeginErrorReadLine();
                    using (t.Cancelar.Token.Register(() => { try { pr.Kill(true); } catch { } }))
                    {
                        string linea;
                        while ((linea = pr.StandardOutput.ReadLine()) != null)
                        {
                            var m = marca.Match(linea);
                            if (m.Success) { actual = Path.GetFileName(m.Groups[1].Value.Trim()); t.Hechos = textos.Count; continue; }
                            var l = linea.Trim();
                            if (l.StartsWith("{"))
                            {
                                try
                                {
                                    using (var doc = System.Text.Json.JsonDocument.Parse(l))
                                    {
                                        var raiz = doc.RootElement;
                                        System.Text.Json.JsonElement je;
                                        string archivo = raiz.TryGetProperty("file", out je) ? Path.GetFileName(je.GetString()) : actual;
                                        var palabras = new List<Palabra>();
                                        if (raiz.TryGetProperty("words", out je) && je.ValueKind == System.Text.Json.JsonValueKind.Array)
                                            foreach (var w in je.EnumerateArray())
                                            {
                                                var p = new Palabra();
                                                System.Text.Json.JsonElement x, g;
                                                if (w.TryGetProperty("text", out x)) p.Texto = x.GetString() ?? "";
                                                if (w.TryGetProperty("separator", out x) && x.ValueKind == System.Text.Json.JsonValueKind.String) p.Sep = x.GetString();
                                                if (w.TryGetProperty("geometry", out g))
                                                {
                                                    if (g.TryGetProperty("center_x", out x)) p.Cx = x.GetDouble();
                                                    if (g.TryGetProperty("center_y", out x)) p.Cy = x.GetDouble();
                                                    if (g.TryGetProperty("height", out x)) p.Alto = x.GetDouble();
                                                }
                                                palabras.Add(p);
                                            }
                                        if (archivo != null) { textos[archivo] = Filas(palabras); t.Hechos = textos.Count; }
                                    }
                                }
                                catch (Exception ex) { t.Anotar("JSON no válido (" + actual + "): " + ex.Message); }
                            }
                            else if (l.Length > 0 && !l.StartsWith("Processing directory")) t.Anotar(l);
                        }
                        pr.WaitForExit();
                        if (pr.ExitCode != 0) t.Anotar("chrome-lens.exe terminó con código " + pr.ExitCode);
                    }
                }
                foreach (var kv in porNombre)
                {
                    string txt;
                    if (textos.TryGetValue(kv.Key, out txt)) kv.Value.Texto = Guiones.Ajustar(Pulir(txt, idioma), kv.Value.Imagen, idioma);
                    else { kv.Value.Fallo = true; t.Fallidos++; }
                }
                t.Hechos = t.Total;
                try { Directory.Delete(carpetaTemp, true); } catch { }
            });
            return t;
        }

        public sealed class Palabra { public string Texto = "", Sep = " "; public double Cx, Cy, Alto = 1; }

        // Lens confunde a veces letras latinas con sus gemelas cirílicas o griegas («cор»).
        static readonly HashSet<string> NoLatinos = new HashSet<string> { "ru", "uk", "bg", "sr", "mk", "be", "kk", "ky", "mn", "tg", "el" };
        static readonly Dictionary<char, char> Homoglifos = new Dictionary<char, char>
        {
            {'а','a'},{'е','e'},{'о','o'},{'р','p'},{'с','c'},{'у','y'},{'х','x'},{'і','i'},{'ј','j'},{'ѕ','s'},{'ԁ','d'},{'һ','h'},
            {'А','A'},{'В','B'},{'Е','E'},{'К','K'},{'М','M'},{'Н','H'},{'О','O'},{'Р','P'},{'С','C'},{'Т','T'},{'Х','X'},{'І','I'},{'Ј','J'},{'Ѕ','S'},
            {'ο','o'},{'α','a'},{'ν','v'},{'Α','A'},{'Β','B'},{'Ε','E'},{'Ζ','Z'},{'Η','H'},{'Ι','I'},{'Κ','K'},{'Μ','M'},{'Ν','N'},{'Ο','O'},{'Ρ','P'},{'Τ','T'},{'Υ','Y'},{'Χ','X'}
        };

        // Agrupa palabras en filas (centro vertical a menos de media altura de la letra más alta, no
        // de la palabra: los guiones de diálogo son muy bajos) y las ordena de izquierda a derecha.
        public static string Filas(List<Palabra> palabras)
        {
            var filas = new List<List<Palabra>>();
            foreach (var p in palabras.Where(p => p.Texto.Length > 0).OrderBy(p => p.Cy))
            {
                var fila = filas.FirstOrDefault(f => Math.Abs(f.Average(q => q.Cy) - p.Cy) <= Math.Max(f.Max(q => q.Alto), p.Alto) * 0.5);
                if (fila != null) fila.Add(p); else filas.Add(new List<Palabra> { p });
            }
            return string.Join("\n", filas.Select(f =>
            {
                var sb = new StringBuilder(); var o = f.OrderBy(q => q.Cx).ToList();
                for (int i = 0; i < o.Count; i++) { sb.Append(o[i].Texto); if (i < o.Count - 1) sb.Append(string.IsNullOrEmpty(o[i].Sep) ? "" : " "); }
                return Regex.Replace(sb.ToString(), @"\s+", " ").Trim();
            }));
        }
        // Retoques del texto: guiones de diálogo sueltos, puntos suspensivos en línea aparte y el
        // espacio tras el guion de diálogo, que Lens pone a veces sí y a veces no: en castellano va
        // pegado («-Hola»), en el resto de idiomas con espacio («- Hello»).
        public static string Pulir(string texto, string idioma = "")
        {
            var l = texto.Replace("\r", "").Split('\n').Select(x => x.Trim()).Where(x => x.Length > 0).ToList();
            for (int i = 0; i < l.Count - 1; i++)
                if ((l[i] == "-" || l[i] == "–" || l[i] == "—") ) { l[i] = "- " + l[i + 1]; l.RemoveAt(i + 1); }
            for (int i = 0; i < l.Count; i++)
            {
                if (l[i] != "..." && l[i] != "…") continue;
                if (i > 0 && !l[i - 1].EndsWith(".")) { l[i - 1] += " " + l[i]; l.RemoveAt(i); i--; }
                else if (i + 1 < l.Count) { l[i] = l[i] + " " + l[i + 1]; l.RemoveAt(i + 1); }
            }
            if (!NoLatinos.Contains(idioma))
                for (int i = 0; i < l.Count; i++)
                {
                    var sb = new StringBuilder(l[i]);
                    for (int k = 0; k < sb.Length; k++) { char r; if (Homoglifos.TryGetValue(sb[k], out r)) sb[k] = r; }
                    l[i] = sb.ToString();
                }
            bool pegado = idioma == "es";
            for (int i = 0; i < l.Count; i++)
            {
                var m = Regex.Match(l[i], @"^[-–—]\s*(?=[^\s\-–—])");
                if (m.Success) l[i] = (pegado ? "-" : "- ") + l[i].Substring(m.Length);
            }
            return string.Join("\n", l);
        }

        public static int EscribirSrt(List<Cue> cues, string ruta)
        {
            var sb = new StringBuilder(); int n = 0;
            foreach (var c in cues)
            {
                if (string.IsNullOrWhiteSpace(c.Texto)) continue;
                n++;
                sb.Append(n).Append("\r\n").Append(T(c.InicioMs)).Append(" --> ").Append(T(c.FinMs)).Append("\r\n");
                sb.Append(c.Texto.Replace("\n", "\r\n")).Append("\r\n\r\n");
            }
            File.WriteAllText(ruta, sb.ToString(), Encoding.UTF8); // UTF-8 con BOM
            return n;
        }
        static string T(long ms)
        {
            if (ms < 0) ms = 0;
            return string.Format("{0:00}:{1:00}:{2:00},{3:000}", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000);
        }
    }
}
'@

function Initialize-HdzOcr {
    if ('HdzOcr.Ocr' -as [type]) { return }
    Add-Type -TypeDefinition $script:HdzOcrCSharp -Language CSharp -WarningAction SilentlyContinue
}

# Código de idioma para Lens (BCP 47 corto) a partir del de la pista (spa, eng, fre, es-419...).
function Get-HdzOcrIdioma([string]$lang) {
    $l = "$lang".Trim().ToLowerInvariant()
    if (-not $l -or $l -in @('und', 'unk', 'mul', 'zxx')) { return 'en' }
    if ($l -match '^([a-z]{2})(-|$)') { return $Matches[1] }
    $b = @{ fre='fr'; ger='de'; chi='zh'; dut='nl'; cze='cs'; gre='el'; per='fa'; rum='ro'; slo='sk'; ice='is'; alb='sq'; arm='hy'; baq='eu'; mac='mk'; may='ms'; bur='my'; geo='ka'; wel='cy'; tib='bo'; lat='es' }
    if ($b.ContainsKey($l)) { return $b[$l] }
    foreach ($c in [Globalization.CultureInfo]::GetCultures([Globalization.CultureTypes]::NeutralCultures)) {
        if ($c.ThreeLetterISOLanguageName -eq $l -and $c.TwoLetterISOLanguageName.Length -eq 2) { return $c.TwoLetterISOLanguageName }
    }
    return 'en'
}

# Idioma de un texto ya leído (pistas sin idioma, 'und'): cuenta palabras muy frecuentes de cada
# idioma. Devuelve el código de tres letras (spa, eng, fre, ger, ita, por) o '' si no está claro.
function Get-HdzIdiomaTextoOcr([string[]]$Textos) {
    $t = (@($Textos) -join ' ').ToLowerInvariant()
    $palabras = @([regex]::Matches($t, "[\p{L}']+") | ForEach-Object Value)
    if ($palabras.Count -lt 40) { return '' }
    $listas = [ordered]@{
        spa = 'que el los las del por con una para pero está esto eso qué cómo aquí muy sí también todo nos yo tú usted vamos puedo tengo hay bien ahora gracias dónde porque quiero era'
        eng = "the and you to of is it that what this we have don't i'm it's are was with for my your not can just know all here there will be he she they"
        fre = "le les des et est je tu vous nous qui pas ne une il elle c'est ce pour avec mais sur oui moi suis au du ça très"
        ger = 'der die das und ich du nicht ist sie wir ein eine zu mit was ja nein auf den dem sich auch hier bin hast mir'
        ita = 'il di che non per sono mi ti ho è ma cosa questo come gli della perché sei io tu siamo qui molto anche'
        por = 'não você é um uma eu com para os mas isso está meu ele ela já muito aqui sim obrigado está fazer'
    }
    $cuenta = [ordered]@{}
    foreach ($k in $listas.Keys) {
        $set = [Collections.Generic.HashSet[string]]::new([string[]]($listas[$k] -split '\s+'))
        $cuenta[$k] = @($palabras | Where-Object { $set.Contains($_) }).Count
    }
    $orden = @($cuenta.GetEnumerator() | Sort-Object Value -Descending)
    $mejor = $orden[0]; $segundo = $orden[1].Value
    if ($mejor.Value -ge 15 -and $mejor.Value -ge 1.5 * $segundo -and ($mejor.Value / $palabras.Count) -ge 0.05) { return $mejor.Key }
    return ''
}

function Get-HdzOcrCarpeta {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::GetTempPath() }
    Join-Path $base 'HD ZERO Studio\ocr'
}

# Devuelve la ruta de chrome-lens.exe; lo descarga y verifica la primera vez.
function Get-HdzLensStandalone([switch]$NoDescargar) {
    $carpeta = Get-HdzOcrCarpeta
    $exe = Join-Path $carpeta "$($script:HdzOcrLensCarpeta)\chrome-lens.exe"
    if (Test-Path -LiteralPath $exe) { return $exe }
    if ($NoDescargar) { return $null }
    [void][IO.Directory]::CreateDirectory($carpeta)
    $archivo = Join-Path $carpeta "$($script:HdzOcrLensCarpeta).7z"
    Write-Host "   -> Descargando Google Lens Standalone (Chrome-Lens-OCR v3.4.0, ~12 MB)..." -ForegroundColor Gray
    $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try { Invoke-WebRequest -Uri $script:HdzOcrLensUrl -OutFile $archivo -UseBasicParsing -ErrorAction Stop }
    finally { $ProgressPreference = $pp }
    $hash = (Get-FileHash -LiteralPath $archivo -Algorithm SHA256).Hash
    if ($hash -ne $script:HdzOcrLensSha256) {
        Remove-Item -LiteralPath $archivo -Force -ErrorAction SilentlyContinue
        throw "La descarga de Chrome-Lens-OCR no coincide con la huella esperada (SHA-256 $hash)."
    }
    & tar.exe -xf $archivo -C $carpeta
    $codigo = $LASTEXITCODE
    Remove-Item -LiteralPath $archivo -Force -ErrorAction SilentlyContinue
    if ($codigo -ne 0 -or -not (Test-Path -LiteralPath $exe)) { throw "No se pudo descomprimir Chrome-Lens-OCR (tar exit=$codigo)." }
    return $exe
}

# Convierte un .sup (PGS) o un .idx/.sub (VobSub) a .srt. Devuelve un objeto con Srt (ruta o $null), Lineas, Fallidos y Error.
# -Progreso: scriptblock opcional que recibe (hechos, total); se llama desde este hilo.
function Convert-HdzSupASrt {
    param(
        [Parameter(Mandatory)][string]$Sup,
        [ValidateSet('LENS_SHARP', 'LENS_STANDALONE')][string]$Motor = 'LENS_SHARP',
        [string]$Idioma = '',
        [string]$Srt = '',
        [int]$Paralelo = 4,
        [scriptblock]$Progreso = $null
    )
    Initialize-HdzOcr
    $supAbs = (Resolve-Path -LiteralPath $Sup).ProviderPath
    if (-not $Srt) { $Srt = [IO.Path]::ChangeExtension($supAbs, '.srt') }
    if (-not $Idioma) {
        $Idioma = if ([IO.Path]::GetFileNameWithoutExtension($supAbs) -match '_([a-z]{2,3}(-[a-z0-9]+)?)$') { $Matches[1] } else { 'und' }
    }
    $lensLang = Get-HdzOcrIdioma $Idioma
    $res = [ordered]@{ Srt = $null; Lineas = 0; Total = 0; Fallidos = 0; Error = ''; Log = ''; Idioma = '' }

    $cues = if ([IO.Path]::GetExtension($supAbs) -match '(?i)^\.(idx|sub)$') { [HdzOcr.LectorVobSub]::Leer($supAbs) } else { [HdzOcr.LectorPgs]::Leer($supAbs) }
    $res.Total = $cues.Count
    if ($cues.Count -eq 0) { $res.Error = 'El archivo no contiene subtítulos con imagen.'; return [PSCustomObject]$res }

    $trabajo = if ($Motor -eq 'LENS_STANDALONE') {
        $exe = Get-HdzLensStandalone
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("hdz_lens_" + [guid]::NewGuid().ToString('N'))
        [HdzOcr.Ocr]::IniciarStandalone($cues, $exe, $lensLang, $tmp)
    } else {
        [HdzOcr.Ocr]::IniciarSharp($cues, $lensLang, $Paralelo)
    }
    try {
        while (-not $trabajo.Tarea.Wait(400)) { if ($Progreso) { & $Progreso $trabajo.Hechos $trabajo.Total } }
    } finally {
        if (-not $trabajo.Tarea.IsCompleted) { $trabajo.Cancelar.Cancel(); try { [void]$trabajo.Tarea.Wait(5000) } catch {} }
    }
    if ($trabajo.Tarea.IsFaulted) { $res.Error = "$($trabajo.Tarea.Exception.GetBaseException().Message)" }
    elseif ($trabajo.Error) { $res.Error = $trabajo.Error }
    if ($Progreso) { & $Progreso $trabajo.Total $trabajo.Total }
    $res.Fallidos = $trabajo.Fallidos
    $res.Log = $trabajo.Log
    $conTexto = @($cues | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Texto) }).Count
    if ($conTexto -eq 0) {
        if (-not $res.Error) { $res.Error = 'Google Lens no devolvió texto para ninguna imagen.' }
        return [PSCustomObject]$res
    }
    # Pista sin idioma: se deduce del texto leído y se repasan los retoques que dependen del
    # idioma (guion de diálogo pegado en castellano, homoglifos), que se hicieron suponiendo inglés.
    if ("$Idioma".ToLowerInvariant() -in @('und', 'unk', 'mul', 'zxx', '')) {
        $res.Idioma = Get-HdzIdiomaTextoOcr @($cues | ForEach-Object { $_.Texto })
        if ($res.Idioma) {
            $nuevo = Get-HdzOcrIdioma $res.Idioma
            foreach ($c in $cues) { if ($c.Texto) { $c.Texto = [HdzOcr.Ocr]::Pulir($c.Texto, $nuevo) } }
        }
    }
    $res.Lineas = [HdzOcr.Ocr]::EscribirSrt($cues, $Srt)
    $res.Srt = $Srt
    return [PSCustomObject]$res
}
