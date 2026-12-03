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

            // Fusiona repeticiones (puntos de adquisición): misma imagen pegada a la anterior.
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

        static Imagen RecortarTransparente(Imagen s)
        {
            int x0 = s.Ancho, y0 = s.Alto, x1 = -1, y1 = -1;
            for (int y = 0; y < s.Alto; y++)
                for (int x = 0; x < s.Ancho; x++)
                    if (s.Rgba[(y * s.Ancho + x) * 4 + 3] > 16) { if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; }
            if (x1 < 0) return null;
            return Recortar(s, x0, y0, x1 - x0 + 1, y1 - y0 + 1);
        }

        static ulong Huella(Imagen img)
        {
            ulong h = 14695981039346656037UL;
            h = (h ^ (ulong)img.Ancho) * 1099511628211UL; h = (h ^ (ulong)img.Alto) * 1099511628211UL;
            foreach (byte x in img.Rgba) h = (h ^ x) * 1099511628211UL;
            return h;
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
        public static byte[] ParaOcr(Imagen img, out int ancho, out int alto)
        {
            const int margen = 16, maximo = 1200;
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
                            string txt = "", sep = null;
                            foreach (var wf in PbR.Campos(x.Datos))
                            {
                                if (wf.Num == 2 && wf.Datos != null) txt = Encoding.UTF8.GetString(wf.Datos);
                                else if (wf.Num == 3 && wf.Datos != null) sep = Encoding.UTF8.GetString(wf.Datos);
                            }
                            palabras.Add(new KeyValuePair<string, string>(txt, sep));
                        }
                        else if (x.Num == 2 && x.Datos != null)
                        {
                            foreach (var g in PbR.Campos(x.Datos)) if (g.Num == 1 && g.Datos != null)
                            {
                                double cx = 0, cy = 0, hh = 0; int tipo = 0;
                                foreach (var bb in PbR.Campos(g.Datos))
                                {
                                    if (bb.Tipo == 5 && bb.Num == 1) cx = PbR.Float(bb);
                                    else if (bb.Tipo == 5 && bb.Num == 2) cy = PbR.Float(bb);
                                    else if (bb.Tipo == 5 && bb.Num == 4) hh = PbR.Float(bb);
                                    else if (bb.Num == 6 && bb.Tipo == 0) tipo = (int)bb.Valor;
                                }
                                if (tipo == 1) { l.Cx = cx; l.Cy = cy; l.Alto = hh; l.Caja = true; }
                            }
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
            return string.Join("\n", OrdenLectura(lineas));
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
                            try { c.Texto = Pulir(await ClienteLens.Reconocer(png, w, h, idioma, t.Cancelar.Token).ConfigureAwait(false)); break; }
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
                    if (textos.TryGetValue(kv.Key, out txt)) kv.Value.Texto = Pulir(txt);
                    else { kv.Value.Fallo = true; t.Fallidos++; }
                }
                t.Hechos = t.Total;
                try { Directory.Delete(carpetaTemp, true); } catch { }
            });
            return t;
        }

        public sealed class Palabra { public string Texto = "", Sep = " "; public double Cx, Cy, Alto = 1; }

        // Agrupa palabras en filas (centro vertical a menos de media altura) y las ordena.
        public static string Filas(List<Palabra> palabras)
        {
            var filas = new List<List<Palabra>>();
            foreach (var p in palabras.Where(p => p.Texto.Length > 0).OrderBy(p => p.Cy))
            {
                var fila = filas.FirstOrDefault(f => Math.Abs(f.Average(q => q.Cy) - p.Cy) <= Math.Min(f[0].Alto, p.Alto) * 0.5);
                if (fila != null) fila.Add(p); else filas.Add(new List<Palabra> { p });
            }
            return string.Join("\n", filas.Select(f =>
            {
                var sb = new StringBuilder(); var o = f.OrderBy(q => q.Cx).ToList();
                for (int i = 0; i < o.Count; i++) { sb.Append(o[i].Texto); if (i < o.Count - 1) sb.Append(string.IsNullOrEmpty(o[i].Sep) ? "" : " "); }
                return Regex.Replace(sb.ToString(), @"\s+", " ").Trim();
            }));
        }
        // Retoques del texto: guiones de diálogo sueltos y puntos suspensivos en línea aparte.
        public static string Pulir(string texto)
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

# Convierte un .sup a .srt. Devuelve un objeto con Srt (ruta o $null), Lineas, Fallidos y Error.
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
    $res = [ordered]@{ Srt = $null; Lineas = 0; Total = 0; Fallidos = 0; Error = ''; Log = '' }

    $cues = [HdzOcr.LectorPgs]::Leer($supAbs)
    $res.Total = $cues.Count
    if ($cues.Count -eq 0) { $res.Error = 'El .sup no contiene subtítulos con imagen.'; return [PSCustomObject]$res }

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
    $res.Lineas = [HdzOcr.Ocr]::EscribirSrt($cues, $Srt)
    $res.Srt = $Srt
    return [PSCustomObject]$res
}
