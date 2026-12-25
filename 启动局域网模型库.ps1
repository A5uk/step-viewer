param(
    [int]$Port = 8080,
    [string]$ModelsDir = "",
    [bool]$AllowUpload = $true,
    [switch]$OpenBrowser
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($ModelsDir)) {
    $ModelsDir = Join-Path $Root "models"
}
if (-not (Test-Path $ModelsDir)) {
    New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
}
$ModelsDir = [System.IO.Path]::GetFullPath($ModelsDir)
$Root = [System.IO.Path]::GetFullPath($Root)

# 检查 libs/ 是否存在（仅提醒，不阻断启动）
$LibsDir = Join-Path $Root "libs"
$MissingLibs = @()
foreach ($f in @("three.module.js", "OrbitControls.js", "occt-import-js.js", "occt-import-js.wasm")) {
    if (-not (Test-Path (Join-Path $LibsDir $f))) { $MissingLibs += $f }
}

$CSharpSource = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public class StepLanServer
{
    private readonly string _rootDir;
    private readonly string _modelsDir;
    private readonly string _cacheDir;
    private readonly string _notesDir;
    private readonly int _port;
    private readonly bool _allowUpload;
    private readonly long _maxUploadBytes = 200L * 1024L * 1024L;
    private readonly long _maxCacheBytes = 250L * 1024L * 1024L;
    private readonly long _maxNotesBytes = 5L * 1024L * 1024L;
    private TcpListener _listener;
    private volatile bool _running;

    private static readonly HashSet<string> ModelExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        ".step", ".stp", ".iges", ".igs", ".brep"
    };

    public StepLanServer(string rootDir, string modelsDir, int port, bool allowUpload)
    {
        _rootDir = Path.GetFullPath(rootDir);
        _modelsDir = Path.GetFullPath(modelsDir);
        _cacheDir = Path.Combine(_rootDir, "models_cache");
        _notesDir = Path.Combine(_rootDir, "models_notes");
        _port = port;
        _allowUpload = allowUpload;
    }

    public static string[] GetLanIps()
    {
        List<string> preferred = new List<string>();
        List<string> others = new List<string>();
        try
        {
            NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
            foreach (NetworkInterface nic in nics)
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Tunnel) continue;
                string desc = (nic.Description ?? "").ToLowerInvariant();
                bool isVirtual = desc.Contains("virtual") || desc.Contains("vmware") ||
                                 desc.Contains("hyper-v") || desc.Contains("vbox") ||
                                 desc.Contains("docker") || desc.Contains("wsl") ||
                                 desc.Contains("loopback") || desc.Contains("tap") ||
                                 desc.Contains("tun");
                IPInterfaceProperties props = nic.GetIPProperties();
                foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    string ip = ua.Address.ToString();
                    if (ip.StartsWith("127.") || ip.StartsWith("169.254.")) continue;
                    if (!isVirtual && (ip.StartsWith("192.168.") || ip.StartsWith("10.") || Is172Private(ip)))
                    {
                        if (!preferred.Contains(ip)) preferred.Add(ip);
                    }
                    else
                    {
                        if (!others.Contains(ip) && !preferred.Contains(ip)) others.Add(ip);
                    }
                }
            }
        }
        catch { }
        preferred.AddRange(others);
        return preferred.ToArray();
    }

    private static bool Is172Private(string ip)
    {
        string[] parts = ip.Split('.');
        int second;
        if (parts.Length == 4 && parts[0] == "172" && int.TryParse(parts[1], out second))
        {
            return second >= 16 && second <= 31;
        }
        return false;
    }

    public void Start()
    {
        _listener = new TcpListener(IPAddress.Any, _port);
        _listener.Start();
        _running = true;
        ThreadPool.QueueUserWorkItem(AcceptLoop);
    }

    public void Stop()
    {
        _running = false;
        try { if (_listener != null) _listener.Stop(); } catch { }
    }

    private void AcceptLoop(object state)
    {
        while (_running)
        {
            try
            {
                TcpClient client = _listener.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(HandleClientObj, client);
            }
            catch
            {
                if (!_running) break;
            }
        }
    }

    private void HandleClientObj(object obj)
    {
        TcpClient client = (TcpClient)obj;
        try
        {
            client.ReceiveTimeout = 30000;
            client.SendTimeout = 60000;
            using (NetworkStream stream = client.GetStream())
            {
                HandleRequest(stream);
            }
        }
        catch { }
        finally
        {
            try { client.Close(); } catch { }
        }
    }

    private void HandleRequest(NetworkStream stream)
    {
        byte[] headerBuf = new byte[65536];
        int headerRead = 0;
        int headerEnd = -1;

        while (headerRead < headerBuf.Length)
        {
            int n = stream.Read(headerBuf, headerRead, headerBuf.Length - headerRead);
            if (n <= 0) return;
            headerRead += n;
            headerEnd = FindHeaderEnd(headerBuf, headerRead);
            if (headerEnd >= 0) break;
        }
        if (headerEnd < 0)
        {
            SendJson(stream, 400, "Bad Request", "{\"error\":\"Header too large\"}");
            return;
        }

        string headerText = Encoding.ASCII.GetString(headerBuf, 0, headerEnd);
        int bodyStart = headerEnd + 4;
        int leftoverLen = headerRead - bodyStart;

        string[] lines = headerText.Split(new string[] { "\r\n" }, StringSplitOptions.None);
        if (lines.Length == 0) return;
        string[] reqParts = lines[0].Split(' ');
        if (reqParts.Length < 2) return;

        string method = reqParts[0].ToUpperInvariant();
        string rawTarget = reqParts[1];
        string pathPart = rawTarget;
        string queryPart = "";
        int qIdx = rawTarget.IndexOf('?');
        if (qIdx >= 0)
        {
            pathPart = rawTarget.Substring(0, qIdx);
            queryPart = rawTarget.Substring(qIdx + 1);
        }

        Dictionary<string, string> headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 1; i < lines.Length; i++)
        {
            int colon = lines[i].IndexOf(':');
            if (colon > 0)
            {
                string k = lines[i].Substring(0, colon).Trim();
                string v = lines[i].Substring(colon + 1).Trim();
                headers[k] = v;
            }
        }

        string decodedPath;
        try { decodedPath = Uri.UnescapeDataString(pathPart); }
        catch { SendJson(stream, 400, "Bad Request", "{\"error\":\"Invalid path\"}"); return; }

        if (method == "OPTIONS")
        {
            SendEmpty(stream, 204, "No Content");
            return;
        }

        if (decodedPath == "/api/info" && (method == "GET" || method == "HEAD"))
        {
            HandleApiInfo(stream, method == "HEAD");
            return;
        }

        if (decodedPath == "/api/models" && (method == "GET" || method == "HEAD"))
        {
            HandleApiModels(stream, method == "HEAD");
            return;
        }

        if (decodedPath == "/api/upload" && method == "POST")
        {
            HandleApiUpload(stream, queryPart, headers, headerBuf, bodyStart, leftoverLen);
            return;
        }

        if (decodedPath == "/api/cache" && (method == "GET" || method == "HEAD"))
        {
            HandleApiCacheGet(stream, queryPart, method == "HEAD");
            return;
        }

        if (decodedPath == "/api/cache" && method == "POST")
        {
            HandleApiCachePost(stream, queryPart, headers, headerBuf, bodyStart, leftoverLen);
            return;
        }

        if (decodedPath == "/api/notes" && (method == "GET" || method == "HEAD"))
        {
            HandleApiNotesGet(stream, queryPart, method == "HEAD");
            return;
        }

        if (decodedPath == "/api/notes" && method == "POST")
        {
            HandleApiNotesPost(stream, queryPart, headers, headerBuf, bodyStart, leftoverLen);
            return;
        }

        if (decodedPath.StartsWith("/models/", StringComparison.OrdinalIgnoreCase) && (method == "GET" || method == "HEAD"))
        {
            string rel = decodedPath.Substring("/models/".Length);
            HandleServeModel(stream, rel, method == "HEAD");
            return;
        }

        if (method == "GET" || method == "HEAD")
        {
            string rel = decodedPath == "/" ? "index.html" : decodedPath.TrimStart('/');
            HandleServeStatic(stream, rel, method == "HEAD");
            return;
        }

        SendJson(stream, 405, "Method Not Allowed", "{\"error\":\"Method not allowed\"}");
    }

    private void HandleApiInfo(NetworkStream stream, bool headOnly)
    {
        string[] ips = GetLanIps();
        StringBuilder sb = new StringBuilder();
        sb.Append("{\"ok\":true,\"version\":\"v13\",\"port\":");
        sb.Append(_port);
        sb.Append(",\"allowUpload\":");
        sb.Append(_allowUpload ? "true" : "false");
        sb.Append(",\"lanIps\":[");
        for (int i = 0; i < ips.Length; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append('"').Append(JsonEscape(ips[i])).Append('"');
        }
        sb.Append("],\"modelsDir\":\"").Append(JsonEscape(_modelsDir)).Append("\"}");
        SendBytes(stream, 200, "OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(sb.ToString()), true, headOnly);
    }

    private void HandleApiModels(NetworkStream stream, bool headOnly)
    {
        List<FileInfo> files = new List<FileInfo>();
        try
        {
            if (Directory.Exists(_modelsDir))
            {
                CollectModelFiles(_modelsDir, files);
            }
        }
        catch { }

        files.Sort(delegate(FileInfo a, FileInfo b)
        {
            return b.LastWriteTimeUtc.CompareTo(a.LastWriteTimeUtc);
        });

        string basePrefix = _modelsDir.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        StringBuilder sb = new StringBuilder();
        sb.Append("{\"ok\":true,\"models\":[");
        for (int i = 0; i < files.Count; i++)
        {
            FileInfo fi = files[i];
            if (i > 0) sb.Append(',');
            string rel = fi.FullName.StartsWith(basePrefix, StringComparison.OrdinalIgnoreCase)
                ? fi.FullName.Substring(basePrefix.Length)
                : fi.Name;
            string relSlash = rel.Replace(Path.DirectorySeparatorChar, '/');
            string encodedPath = EncodeUrlPath(relSlash);
            long mtimeMs = ToUnixMs(fi.LastWriteTimeUtc);
            long cacheSize = 0;
            bool isCached = TryGetValidCacheSize(relSlash, mtimeMs, fi.Length, out cacheSize);
            bool hasNotes = HasSavedNotes(relSlash);
            sb.Append("{\"path\":\"").Append(JsonEscape(relSlash))
              .Append("\",\"name\":\"").Append(JsonEscape(fi.Name))
              .Append("\",\"size\":").Append(fi.Length)
              .Append(",\"mtime\":\"").Append(fi.LastWriteTime.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture))
              .Append("\",\"mtimeMs\":").Append(mtimeMs)
              .Append(",\"cached\":").Append(isCached ? "true" : "false")
              .Append(",\"cacheSize\":").Append(cacheSize)
              .Append(",\"hasNotes\":").Append(hasNotes ? "true" : "false")
              .Append(",\"cacheUrl\":\"./api/cache?path=").Append(Uri.EscapeDataString(relSlash))
              .Append("\",\"url\":\"./models/").Append(encodedPath).Append("\"}");
        }
        sb.Append("]}");
        SendBytes(stream, 200, "OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(sb.ToString()), true, headOnly);
    }

    private static void CollectModelFiles(string dir, List<FileInfo> results)
    {
        string[] entries = Directory.GetFiles(dir);
        foreach (string p in entries)
        {
            string ext = Path.GetExtension(p);
            if (ModelExts.Contains(ext))
            {
                results.Add(new FileInfo(p));
            }
        }
        string[] subDirs = Directory.GetDirectories(dir);
        foreach (string sd in subDirs)
        {
            CollectModelFiles(sd, results);
        }
    }

    private void HandleApiUpload(NetworkStream stream, string queryPart, Dictionary<string, string> headers, byte[] headerBuf, int bodyStart, int leftoverLen)
    {
        if (!_allowUpload)
        {
            SendJson(stream, 403, "Forbidden", "{\"ok\":false,\"error\":\"当前服务已禁用网页上传，请直接把文件放入 models 文件夹\"}");
            return;
        }

        string rawName = GetQueryParam(queryPart, "name");
        string safeName = SanitizeFileName(rawName);
        string ext = Path.GetExtension(safeName);
        if (!ModelExts.Contains(ext))
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"仅支持 .step / .stp / .iges / .igs / .brep 文件\"}");
            return;
        }

        long contentLength = -1;
        string clStr;
        if (headers.TryGetValue("Content-Length", out clStr))
        {
            long.TryParse(clStr, out contentLength);
        }
        if (contentLength <= 0)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"上传内容为空或缺少 Content-Length\"}");
            return;
        }
        if (contentLength > _maxUploadBytes)
        {
            SendJson(stream, 413, "Payload Too Large", "{\"ok\":false,\"error\":\"文件超过 200 MB 上限\"}");
            return;
        }

        string expect;
        if (headers.TryGetValue("Expect", out expect) && expect.IndexOf("100-continue", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            byte[] cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
            stream.Write(cont, 0, cont.Length);
        }

        if (!Directory.Exists(_modelsDir)) Directory.CreateDirectory(_modelsDir);
        string targetPath = SafeResolve(_modelsDir, safeName);
        if (targetPath == null)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"非法文件名\"}");
            return;
        }
        string tempPath = targetPath + ".uploading_" + Guid.NewGuid().ToString("N");
        try
        {
            long remaining = contentLength;
            using (FileStream fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
            {
                if (leftoverLen > 0)
                {
                    int take = (int)Math.Min(leftoverLen, remaining);
                    fs.Write(headerBuf, bodyStart, take);
                    remaining -= take;
                }
                byte[] buf = new byte[65536];
                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(buf.Length, remaining);
                    int n = stream.Read(buf, 0, toRead);
                    if (n <= 0) throw new IOException("连接提前中断");
                    fs.Write(buf, 0, n);
                    remaining -= n;
                }
            }
            if (File.Exists(targetPath)) File.Delete(targetPath);
            File.Move(tempPath, targetPath);

            FileInfo fi = new FileInfo(targetPath);
            string encoded = EncodeUrlPath(safeName);
            string json = string.Format(
                CultureInfo.InvariantCulture,
                "{{\"ok\":true,\"path\":\"{0}\",\"name\":\"{0}\",\"size\":{1},\"url\":\"./models/{2}\"}}",
                JsonEscape(safeName), fi.Length, encoded
            );
            SendBytes(stream, 200, "OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(json), true, false);
        }
        catch (Exception ex)
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"" + JsonEscape(ex.Message) + "\"}");
        }
    }

    private void HandleApiCacheGet(NetworkStream stream, string queryPart, bool headOnly)
    {
        string rel = GetQueryParam(queryPart, "path");
        if (string.IsNullOrWhiteSpace(rel))
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Cache not found\"}");
            return;
        }
        string modelFull = SafeResolve(_modelsDir, rel);
        if (modelFull == null || !File.Exists(modelFull) || !ModelExts.Contains(Path.GetExtension(modelFull)))
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Model not found\"}");
            return;
        }
        string relSlash = rel.Replace('\\', '/').TrimStart('/');
        FileInfo fi = new FileInfo(modelFull);
        long mtimeMs = ToUnixMs(fi.LastWriteTimeUtc);
        long cacheSize = 0;
        if (!TryGetValidCacheSize(relSlash, mtimeMs, fi.Length, out cacheSize))
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Cache miss\"}");
            return;
        }
        string cacheFile = Path.Combine(_cacheDir, ComputeHash(relSlash) + ".svcache");
        StreamFile(stream, cacheFile, "application/octet-stream", true, headOnly);
    }

    private void HandleApiCachePost(NetworkStream stream, string queryPart, Dictionary<string, string> headers, byte[] headerBuf, int bodyStart, int leftoverLen)
    {
        string rel = GetQueryParam(queryPart, "path");
        if (string.IsNullOrWhiteSpace(rel))
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Missing path\"}");
            return;
        }
        string modelFull = SafeResolve(_modelsDir, rel);
        if (modelFull == null || !File.Exists(modelFull) || !ModelExts.Contains(Path.GetExtension(modelFull)))
        {
            SendJson(stream, 404, "Not Found", "{\"ok\":false,\"error\":\"Model not found\"}");
            return;
        }
        string relSlash = rel.Replace('\\', '/').TrimStart('/');
        FileInfo fi = new FileInfo(modelFull);
        long mtimeMs = ToUnixMs(fi.LastWriteTimeUtc);
        long reqMtime = -1;
        string mtimeStr = GetQueryParam(queryPart, "mtime");
        if (!string.IsNullOrEmpty(mtimeStr)) long.TryParse(mtimeStr, out reqMtime);
        if (reqMtime > 0 && reqMtime != mtimeMs)
        {
            SendJson(stream, 409, "Conflict", "{\"ok\":false,\"error\":\"Model updated\"}");
            return;
        }

        long contentLength = -1;
        string clStr;
        if (headers.TryGetValue("Content-Length", out clStr)) long.TryParse(clStr, out contentLength);
        if (contentLength <= 8 || contentLength > _maxCacheBytes)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid cache size\"}");
            return;
        }

        string expect;
        if (headers.TryGetValue("Expect", out expect) && expect.IndexOf("100-continue", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            byte[] cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
            stream.Write(cont, 0, cont.Length);
        }

        if (!Directory.Exists(_cacheDir)) Directory.CreateDirectory(_cacheDir);
        string hash = ComputeHash(relSlash);
        string cacheFile = Path.Combine(_cacheDir, hash + ".svcache");
        string metaFile = Path.Combine(_cacheDir, hash + ".meta");
        string tempPath = cacheFile + ".tmp_" + Guid.NewGuid().ToString("N");
        try
        {
            long remaining = contentLength;
            using (FileStream fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
            {
                if (leftoverLen > 0)
                {
                    int take = (int)Math.Min(leftoverLen, remaining);
                    fs.Write(headerBuf, bodyStart, take);
                    remaining -= take;
                }
                byte[] buf = new byte[65536];
                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(buf.Length, remaining);
                    int n = stream.Read(buf, 0, toRead);
                    if (n <= 0) throw new IOException("连接提前中断");
                    fs.Write(buf, 0, n);
                    remaining -= n;
                }
            }
            if (File.Exists(cacheFile)) File.Delete(cacheFile);
            File.Move(tempPath, cacheFile);
            File.WriteAllText(metaFile, mtimeMs.ToString(CultureInfo.InvariantCulture) + "|" + fi.Length.ToString(CultureInfo.InvariantCulture), Encoding.ASCII);
            SendJson(stream, 200, "OK", "{\"ok\":true,\"size\":" + contentLength.ToString(CultureInfo.InvariantCulture) + "}");
        }
        catch (Exception ex)
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"" + JsonEscape(ex.Message) + "\"}");
        }
    }

    private bool TryGetValidCacheSize(string relSlash, long mtimeMs, long srcSize, out long cacheSize)
    {
        cacheSize = 0;
        try
        {
            string hash = ComputeHash(relSlash);
            string cacheFile = Path.Combine(_cacheDir, hash + ".svcache");
            string metaFile = Path.Combine(_cacheDir, hash + ".meta");
            if (!File.Exists(cacheFile) || !File.Exists(metaFile)) return false;
            string expected = mtimeMs.ToString(CultureInfo.InvariantCulture) + "|" + srcSize.ToString(CultureInfo.InvariantCulture);
            string actual = File.ReadAllText(metaFile, Encoding.ASCII).Trim();
            if (actual != expected) return false;
            cacheSize = new FileInfo(cacheFile).Length;
            return cacheSize > 8;
        }
        catch { return false; }
    }

    private static string ComputeHash(string text)
    {
        using (SHA256 sha = SHA256.Create())
        {
            byte[] data = sha.ComputeHash(Encoding.UTF8.GetBytes((text ?? "").ToLowerInvariant()));
            StringBuilder sb = new StringBuilder(data.Length * 2);
            for (int i = 0; i < data.Length; i++) sb.Append(data[i].ToString("x2"));
            return sb.ToString();
        }
    }

    private bool HasSavedNotes(string relSlash)
    {
        try
        {
            string noteFile = Path.Combine(_notesDir, ComputeHash(relSlash) + ".json");
            if (!File.Exists(noteFile)) return false;
            string txt = File.ReadAllText(noteFile, Encoding.UTF8);
            return txt.IndexOf("\"id\":", StringComparison.Ordinal) >= 0;
        }
        catch { return false; }
    }

    private void HandleApiNotesGet(NetworkStream stream, string queryPart, bool headOnly)
    {
        string rel = GetQueryParam(queryPart, "path");
        if (string.IsNullOrWhiteSpace(rel))
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Missing path\"}");
            return;
        }
        string relSlash = rel.Replace('\\', '/').TrimStart('/');
        string noteFile = Path.Combine(_notesDir, ComputeHash(relSlash) + ".json");
        if (!File.Exists(noteFile))
        {
            byte[] empty = Encoding.UTF8.GetBytes("{\"ok\":true,\"measures\":[],\"pins\":[]}");
            SendBytes(stream, 200, "OK", "application/json; charset=utf-8", empty, true, headOnly);
            return;
        }
        StreamFile(stream, noteFile, "application/json; charset=utf-8", true, headOnly);
    }

    private void HandleApiNotesPost(NetworkStream stream, string queryPart, Dictionary<string, string> headers, byte[] headerBuf, int bodyStart, int leftoverLen)
    {
        string rel = GetQueryParam(queryPart, "path");
        if (string.IsNullOrWhiteSpace(rel))
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Missing path\"}");
            return;
        }
        string modelFull = SafeResolve(_modelsDir, rel);
        if (modelFull == null || !File.Exists(modelFull) || !ModelExts.Contains(Path.GetExtension(modelFull)))
        {
            SendJson(stream, 404, "Not Found", "{\"ok\":false,\"error\":\"Model not found\"}");
            return;
        }
        long contentLength = -1;
        string clStr;
        if (headers.TryGetValue("Content-Length", out clStr)) long.TryParse(clStr, out contentLength);
        if (contentLength <= 0 || contentLength > _maxNotesBytes)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid notes size\"}");
            return;
        }
        string expect;
        if (headers.TryGetValue("Expect", out expect) && expect.IndexOf("100-continue", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            byte[] cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
            stream.Write(cont, 0, cont.Length);
        }

        string relSlash = rel.Replace('\\', '/').TrimStart('/');
        if (!Directory.Exists(_notesDir)) Directory.CreateDirectory(_notesDir);
        string noteFile = Path.Combine(_notesDir, ComputeHash(relSlash) + ".json");
        string tempPath = noteFile + ".tmp_" + Guid.NewGuid().ToString("N");
        try
        {
            long remaining = contentLength;
            using (FileStream fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, 32768))
            {
                if (leftoverLen > 0)
                {
                    int take = (int)Math.Min(leftoverLen, remaining);
                    fs.Write(headerBuf, bodyStart, take);
                    remaining -= take;
                }
                byte[] buf = new byte[32768];
                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(buf.Length, remaining);
                    int n = stream.Read(buf, 0, toRead);
                    if (n <= 0) throw new IOException("连接提前中断");
                    fs.Write(buf, 0, n);
                    remaining -= n;
                }
            }
            string raw = File.ReadAllText(tempPath, Encoding.UTF8).TrimStart();
            if (!raw.StartsWith("{"))
            {
                try { File.Delete(tempPath); } catch { }
                SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid JSON\"}");
                return;
            }
            if (File.Exists(noteFile)) File.Delete(noteFile);
            File.Move(tempPath, noteFile);
            SendJson(stream, 200, "OK", "{\"ok\":true}");
        }
        catch (Exception ex)
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"" + JsonEscape(ex.Message) + "\"}");
        }
    }

    private void HandleServeModel(NetworkStream stream, string rel, bool headOnly)
    {
        if (string.IsNullOrEmpty(rel))
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Model not found\"}");
            return;
        }
        string full = SafeResolve(_modelsDir, rel);
        if (full == null || !File.Exists(full) || !ModelExts.Contains(Path.GetExtension(full)))
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Model not found\"}");
            return;
        }
        StreamFile(stream, full, "application/octet-stream", true, headOnly);
    }

    private void HandleServeStatic(NetworkStream stream, string rel, bool headOnly)
    {
        if (string.IsNullOrEmpty(rel)) rel = "index.html";
        if (rel.StartsWith("models/", StringComparison.OrdinalIgnoreCase))
        {
            HandleServeModel(stream, rel.Substring("models/".Length), headOnly);
            return;
        }
        string full = SafeResolve(_rootDir, rel);
        if (full == null || !File.Exists(full))
        {
            SendBytes(stream, 404, "Not Found", "text/plain; charset=utf-8", Encoding.UTF8.GetBytes("404 Not Found"), true, headOnly);
            return;
        }
        string ext = Path.GetExtension(full).ToLowerInvariant();
        bool noStore = (ext == ".html" || ext == ".htm" || Path.GetFileName(full).Equals("sw.js", StringComparison.OrdinalIgnoreCase));
        StreamFile(stream, full, GetMimeType(ext), noStore, headOnly);
    }

    private static string SafeResolve(string baseDir, string rel)
    {
        try
        {
            if (rel.IndexOf('\0') >= 0) return null;
            string cleaned = rel.Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
            if (Path.IsPathRooted(cleaned)) return null;
            string full = Path.GetFullPath(Path.Combine(baseDir, cleaned));
            string prefix = baseDir.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            if (!full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return null;
            return full;
        }
        catch { return null; }
    }

    private static string SanitizeFileName(string name)
    {
        if (string.IsNullOrWhiteSpace(name)) return "";
        string file = Path.GetFileName(name.Replace('\\', '/'));
        char[] bad = Path.GetInvalidFileNameChars();
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < file.Length; i++)
        {
            char c = file[i];
            bool isBad = false;
            for (int j = 0; j < bad.Length; j++) { if (bad[j] == c) { isBad = true; break; } }
            sb.Append(isBad ? '_' : c);
        }
        return sb.ToString().Trim();
    }

    private static string GetQueryParam(string query, string key)
    {
        if (string.IsNullOrEmpty(query)) return "";
        string[] pairs = query.Split('&');
        foreach (string p in pairs)
        {
            int eq = p.IndexOf('=');
            if (eq < 0) continue;
            string k = Uri.UnescapeDataString(p.Substring(0, eq).Replace('+', ' '));
            if (string.Equals(k, key, StringComparison.OrdinalIgnoreCase))
            {
                return Uri.UnescapeDataString(p.Substring(eq + 1).Replace('+', ' '));
            }
        }
        return "";
    }

    private static string EncodeUrlPath(string relSlash)
    {
        string[] segs = relSlash.Split('/');
        for (int i = 0; i < segs.Length; i++)
        {
            segs[i] = Uri.EscapeDataString(segs[i]);
        }
        return string.Join("/", segs);
    }

    private static int FindHeaderEnd(byte[] buf, int len)
    {
        for (int i = 0; i <= len - 4; i++)
        {
            if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10) return i;
        }
        return -1;
    }

    private static string GetMimeType(string ext)
    {
        switch (ext)
        {
            case ".html":
            case ".htm": return "text/html; charset=utf-8";
            case ".js":
            case ".mjs": return "application/javascript; charset=utf-8";
            case ".wasm": return "application/wasm";
            case ".json": return "application/json; charset=utf-8";
            case ".css": return "text/css; charset=utf-8";
            case ".svg": return "image/svg+xml";
            case ".png": return "image/png";
            case ".jpg":
            case ".jpeg": return "image/jpeg";
            case ".ico": return "image/x-icon";
            case ".txt":
            case ".md": return "text/plain; charset=utf-8";
            default: return "application/octet-stream";
        }
    }

    private static void StreamFile(NetworkStream stream, string fullPath, string contentType, bool noStore, bool headOnly)
    {
        FileInfo fi = new FileInfo(fullPath);
        StringBuilder hdr = new StringBuilder();
        hdr.Append("HTTP/1.1 200 OK\r\n");
        hdr.Append("Content-Type: ").Append(contentType).Append("\r\n");
        hdr.Append("Content-Length: ").Append(fi.Length).Append("\r\n");
        hdr.Append("Cache-Control: ").Append(noStore ? "no-store, no-cache, must-revalidate" : "public, max-age=86400").Append("\r\n");
        hdr.Append("X-Content-Type-Options: nosniff\r\n");
        hdr.Append("Connection: close\r\n\r\n");
        byte[] hdrBytes = Encoding.ASCII.GetBytes(hdr.ToString());
        stream.Write(hdrBytes, 0, hdrBytes.Length);
        if (headOnly) return;

        using (FileStream fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 65536))
        {
            byte[] buf = new byte[65536];
            int n;
            while ((n = fs.Read(buf, 0, buf.Length)) > 0)
            {
                stream.Write(buf, 0, n);
            }
        }
    }

    private static void SendBytes(NetworkStream stream, int code, string reason, string contentType, byte[] body, bool noStore, bool headOnly)
    {
        StringBuilder hdr = new StringBuilder();
        hdr.Append("HTTP/1.1 ").Append(code).Append(' ').Append(reason).Append("\r\n");
        hdr.Append("Content-Type: ").Append(contentType).Append("\r\n");
        hdr.Append("Content-Length: ").Append(body.Length).Append("\r\n");
        hdr.Append("Cache-Control: ").Append(noStore ? "no-store" : "public, max-age=300").Append("\r\n");
        hdr.Append("X-Content-Type-Options: nosniff\r\n");
        hdr.Append("Connection: close\r\n\r\n");
        byte[] hdrBytes = Encoding.ASCII.GetBytes(hdr.ToString());
        stream.Write(hdrBytes, 0, hdrBytes.Length);
        if (!headOnly && body.Length > 0)
        {
            stream.Write(body, 0, body.Length);
        }
    }

    private static void SendJson(NetworkStream stream, int code, string reason, string json)
    {
        SendBytes(stream, code, reason, "application/json; charset=utf-8", Encoding.UTF8.GetBytes(json), true, false);
    }

    private static void SendEmpty(NetworkStream stream, int code, string reason)
    {
        byte[] hdrBytes = Encoding.ASCII.GetBytes("HTTP/1.1 " + code + " " + reason + "\r\nConnection: close\r\n\r\n");
        stream.Write(hdrBytes, 0, hdrBytes.Length);
    }

    private static long ToUnixMs(DateTime utc)
    {
        DateTime epoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
        return (long)(utc - epoch).TotalMilliseconds;
    }

    private static string JsonEscape(string s)
    {
        if (s == null) return "";
        StringBuilder sb = new StringBuilder(s.Length + 8);
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            switch (c)
            {
                case '\\': sb.Append("\\\\"); break;
                case '"': sb.Append("\\\""); break;
                case '\r': sb.Append("\\r"); break;
                case '\n': sb.Append("\\n"); break;
                case '\t': sb.Append("\\t"); break;
                default:
                    if (c < 32) sb.Append("\\u").Append(((int)c).ToString("x4"));
                    else sb.Append(c);
                    break;
            }
        }
        return sb.ToString();
    }
}
'@

if (-not ("StepLanServer" -as [type])) {
    Add-Type -TypeDefinition $CSharpSource -Language CSharp
}

$server = New-Object StepLanServer($Root, $ModelsDir, $Port, $AllowUpload)
try {
    $server.Start()
} catch {
    Write-Host ""
    Write-Host "[启动失败] 端口 $Port 可能已被占用，或被系统阻止。" -ForegroundColor Red
    Write-Host "详情: $($_.Exception.Message)" -ForegroundColor Yellow
    Write-Host "可尝试改用其他端口，例如: .\启动局域网模型库.ps1 -Port 8088" -ForegroundColor Cyan
    exit 1
}

$lanIps = [StepLanServer]::GetLanIps()
Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  STEP 3D 局域网共用模型库已启动 (v13 · 数据不出厂)" -ForegroundColor Green
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  本机访问 : http://localhost:$Port/" -ForegroundColor White
if ($lanIps.Length -gt 0) {
    foreach ($ip in $lanIps) {
        Write-Host "  车间手机 : http://${ip}:$Port/" -ForegroundColor Yellow
    }
} else {
    Write-Host "  车间手机 : 未检测到局域网 IP，请确认电脑已连接工厂 Wi-Fi / 网线" -ForegroundColor Yellow
}
Write-Host "  模型目录 : $ModelsDir" -ForegroundColor Gray
Write-Host "  网页上传 : $(if ($AllowUpload) { '已开启' } else { '已关闭（仅读取 models 目录）' })" -ForegroundColor Gray
if ($MissingLibs.Count -gt 0) {
    Write-Host ""
    Write-Host "  [提醒] libs/ 目录下缺少: $($MissingLibs -join ', ')" -ForegroundColor Red
    Write-Host "         请把原有的 libs/ 文件夹放入 $Root\libs\" -ForegroundColor Yellow
}
Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  首次启动如弹出 Windows 防火墙提示，请勾选「专用网络」并点「允许访问」。" -ForegroundColor DarkCyan
Write-Host "  把 .step / .stp / .iges 文件放进 models 文件夹即可全员共享查看。" -ForegroundColor DarkCyan
Write-Host "  按 Ctrl + C 停止服务。" -ForegroundColor DarkGray
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""

if ($OpenBrowser) {
    Start-Process "http://localhost:$Port/"
}

try {
    while ($true) {
        Start-Sleep -Seconds 1
    }
} finally {
    $server.Stop()
    Write-Host "服务已停止。" -ForegroundColor Gray
}
