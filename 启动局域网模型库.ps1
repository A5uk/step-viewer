param(
    [int]$Port = 8080,
    [string]$ModelsDir = "",
    [bool]$AllowUpload = $true,
    [string]$Token = "",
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
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

public class StepLanServer
{
    private readonly string _rootDir;
    private readonly string _modelsDir;
    private readonly string _cacheDir;
    private readonly string _notesDir;
    private readonly int _port;
    private readonly bool _allowUpload;
    private readonly string _token;
    private readonly long _maxUploadBytes = 200L * 1024L * 1024L;
    private readonly long _maxCacheBytes = 250L * 1024L * 1024L;
    private readonly long _maxNotesBytes = 512L * 1024L;
    private const int MaxNoteItems = 200;
    private const int MaxNoteStringLen = 500;
    private const int MaxConcurrentConns = 32;
    private const int HeaderReadTimeoutMs = 10000;
    private const int NotesReadTimeoutMs = 30000;
    private const int MaxModelScanDepth = 12;
    private const uint MaxSvc1JsonBytes = 16U * 1024U * 1024U;
    private readonly SemaphoreSlim _connSemaphore = new SemaphoreSlim(MaxConcurrentConns, MaxConcurrentConns);
    private readonly object _fileWriteLock = new object();
    private static readonly object IpCacheLock = new object();
    private static HashSet<string> _cachedLocalPrivateIps = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    private static DateTime _ipCacheExpiryUtc = DateTime.MinValue;
    private TcpListener _listener;
    private volatile bool _running;

    private static readonly HashSet<string> ModelExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        ".step", ".stp", ".iges", ".igs", ".brep"
    };

    private static readonly HashSet<string> StaticWhitelist = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        "index.html",
        "sw.js",
        "manifest.json",
        "egg-data.js",
        "libs/three.module.js",
        "libs/OrbitControls.js",
        "libs/occt-import-js.js",
        "libs/occt-import-js.wasm"
    };

    private static readonly HashSet<string> IconExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        ".png", ".svg", ".ico", ".jpg", ".jpeg", ".webp"
    };

    public StepLanServer(string rootDir, string modelsDir, int port, bool allowUpload, string token)
    {
        _rootDir = Path.GetFullPath(rootDir);
        _modelsDir = Path.GetFullPath(modelsDir);
        _cacheDir = Path.Combine(_rootDir, "models_cache");
        _notesDir = Path.Combine(_rootDir, "models_notes");
        _port = port;
        _allowUpload = allowUpload;
        _token = (token ?? "").Trim();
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
                    if (!isVirtual && IsPrivateIPv4(ip))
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

    private static bool IsPrivateIPv4(string ip)
    {
        if (string.IsNullOrEmpty(ip)) return false;
        string[] parts = ip.Split('.');
        if (parts.Length != 4) return false;
        int b0, b1, b2, b3;
        if (!int.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out b0) ||
            !int.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out b1) ||
            !int.TryParse(parts[2], NumberStyles.None, CultureInfo.InvariantCulture, out b2) ||
            !int.TryParse(parts[3], NumberStyles.None, CultureInfo.InvariantCulture, out b3))
        {
            return false;
        }
        if (b0 < 0 || b0 > 255 || b1 < 0 || b1 > 255 || b2 < 0 || b2 > 255 || b3 < 0 || b3 > 255) return false;
        if (b0 == 10) return true;
        if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
        if (b0 == 192 && b1 == 168) return true;
        return false;
    }

    private static HashSet<string> GetLocalPrivateIps()
    {
        lock (IpCacheLock)
        {
            if (DateTime.UtcNow < _ipCacheExpiryUtc && _cachedLocalPrivateIps != null)
            {
                return _cachedLocalPrivateIps;
            }
            HashSet<string> set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
                foreach (NetworkInterface nic in nics)
                {
                    if (nic.OperationalStatus != OperationalStatus.Up) continue;
                    if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                    IPInterfaceProperties props = nic.GetIPProperties();
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        string ip = ua.Address.ToString();
                        if (IsPrivateIPv4(ip)) set.Add(ip);
                    }
                }
            }
            catch { }
            _cachedLocalPrivateIps = set;
            _ipCacheExpiryUtc = DateTime.UtcNow.AddSeconds(10);
            return set;
        }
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
                if (!_connSemaphore.Wait(0))
                {
                    try
                    {
                        client.SendTimeout = 2000;
                        using (NetworkStream busyStream = client.GetStream())
                        {
                            SendJson(busyStream, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"服务器繁忙，请稍后重试\"}");
                        }
                    }
                    catch { }
                    finally
                    {
                        try { client.Close(); } catch { }
                    }
                    continue;
                }
                if (!ThreadPool.QueueUserWorkItem(HandleClientObj, client))
                {
                    _connSemaphore.Release();
                    try { client.Close(); } catch { }
                }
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
            _connSemaphore.Release();
        }
    }

    private void HandleRequest(NetworkStream stream)
    {
        byte[] headerBuf = new byte[65536];
        int headerRead = 0;
        int headerEnd = -1;
        Stopwatch headerSw = Stopwatch.StartNew();

        try
        {
            while (headerRead < headerBuf.Length)
            {
                long remMs = HeaderReadTimeoutMs - headerSw.ElapsedMilliseconds;
                if (remMs <= 0)
                {
                    SendJson(stream, 408, "Request Timeout", "{\"error\":\"Header read timeout\"}");
                    return;
                }
                stream.ReadTimeout = (int)remMs;
                int n = stream.Read(headerBuf, headerRead, headerBuf.Length - headerRead);
                if (n <= 0) return;
                headerRead += n;
                headerEnd = FindHeaderEnd(headerBuf, headerRead);
                if (headerEnd >= 0) break;
            }
        }
        catch (IOException)
        {
            if (headerSw.ElapsedMilliseconds >= HeaderReadTimeoutMs - 100)
            {
                try { SendJson(stream, 408, "Request Timeout", "{\"error\":\"Header read timeout\"}"); } catch { }
            }
            return;
        }
        stream.ReadTimeout = 30000;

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

        string reqHost;
        int reqPort;
        int hostErrCode;
        string hostErrMsg;
        if (!ValidateHostHeader(headers, out reqHost, out reqPort, out hostErrCode, out hostErrMsg))
        {
            SendJson(stream, hostErrCode, hostErrCode == 400 ? "Bad Request" : "Forbidden", "{\"error\":\"" + JsonEscape(hostErrMsg) + "\"}");
            return;
        }

        string decodedPath;
        try { decodedPath = Uri.UnescapeDataString(pathPart); }
        catch { SendJson(stream, 400, "Bad Request", "{\"error\":\"Invalid path\"}"); return; }

        string normalizedPath = NormalizeUrlPath(decodedPath);
        if (normalizedPath == null)
        {
            SendJson(stream, 400, "Bad Request", "{\"error\":\"Invalid path\"}");
            return;
        }

        Dictionary<string, string> queryParams;
        if (!TryParseQuery(queryPart, out queryParams))
        {
            SendJson(stream, 400, "Bad Request", "{\"error\":\"Invalid query string\"}");
            return;
        }

        try
        {
            if (method == "OPTIONS")
            {
                SendEmpty(stream, 204, "No Content");
                return;
            }

            if (normalizedPath == "/api/info" && (method == "GET" || method == "HEAD"))
            {
                HandleApiInfo(stream, method == "HEAD");
                return;
            }

            if (normalizedPath == "/api/models" && (method == "GET" || method == "HEAD"))
            {
                HandleApiModels(stream, method == "HEAD");
                return;
            }

            if (normalizedPath == "/api/upload" && method == "POST")
            {
                if (!ValidateWriteRequest(stream, headers, reqHost, reqPort, "application/octet-stream")) return;
                HandleApiUpload(stream, queryParams, headers, headerBuf, bodyStart, leftoverLen);
                return;
            }

            if (normalizedPath == "/api/cache" && (method == "GET" || method == "HEAD"))
            {
                HandleApiCacheGet(stream, queryParams, method == "HEAD");
                return;
            }

            if (normalizedPath == "/api/cache" && method == "POST")
            {
                if (!ValidateWriteRequest(stream, headers, reqHost, reqPort, "application/octet-stream")) return;
                HandleApiCachePost(stream, queryParams, headers, headerBuf, bodyStart, leftoverLen);
                return;
            }

            if (normalizedPath == "/api/notes" && (method == "GET" || method == "HEAD"))
            {
                HandleApiNotesGet(stream, queryParams, method == "HEAD");
                return;
            }

            if (normalizedPath == "/api/notes" && method == "POST")
            {
                if (!ValidateWriteRequest(stream, headers, reqHost, reqPort, "application/json")) return;
                HandleApiNotesPost(stream, queryParams, headers, headerBuf, bodyStart, leftoverLen);
                return;
            }

            if (normalizedPath.StartsWith("/models/", StringComparison.OrdinalIgnoreCase) && (method == "GET" || method == "HEAD"))
            {
                string rel = normalizedPath.Substring("/models/".Length);
                HandleServeModel(stream, rel, method == "HEAD");
                return;
            }

            if (string.Equals(normalizedPath, "/models", StringComparison.OrdinalIgnoreCase))
            {
                SendBytes(stream, 404, "Not Found", "text/plain; charset=utf-8", Encoding.UTF8.GetBytes("404 Not Found"), true, method == "HEAD");
                return;
            }

            if (method == "GET" || method == "HEAD")
            {
                string rel = normalizedPath == "/" ? "index.html" : normalizedPath.TrimStart('/');
                HandleServeStatic(stream, rel, method == "HEAD");
                return;
            }

            SendJson(stream, 405, "Method Not Allowed", "{\"error\":\"Method not allowed\"}");
        }
        catch (Exception ex)
        {
            Console.WriteLine("[ERROR] Request failed (" + method + " " + normalizedPath + "): " + ex.Message);
            try { SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"服务器内部错误\"}"); } catch { }
        }
    }

    private bool ValidateWriteRequest(NetworkStream stream, Dictionary<string, string> headers, string reqHost, int reqPort, string requiredContentType)
    {
        string fetchSite;
        if (headers.TryGetValue("Sec-Fetch-Site", out fetchSite))
        {
            if (string.Equals(fetchSite.Trim(), "cross-site", StringComparison.OrdinalIgnoreCase))
            {
                SendJson(stream, 403, "Forbidden", "{\"ok\":false,\"error\":\"禁止跨站写入请求\"}");
                return false;
            }
        }

        string origin;
        if (headers.TryGetValue("Origin", out origin))
        {
            if (!IsSameOrigin(origin.Trim(), reqHost, reqPort))
            {
                SendJson(stream, 403, "Forbidden", "{\"ok\":false,\"error\":\"禁止跨源写入请求\"}");
                return false;
            }
        }

        string ctHeader;
        if (!headers.TryGetValue("Content-Type", out ctHeader) || !IsExpectedContentType(ctHeader, requiredContentType))
        {
            SendJson(stream, 415, "Unsupported Media Type", "{\"ok\":false,\"error\":\"不支持的 Content-Type\"}");
            return false;
        }

        if (!CheckWriteToken(headers))
        {
            SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"error\":\"缺少或无效的访问令牌 (X-Step-Token)\"}");
            return false;
        }

        return true;
    }

    private bool CheckWriteToken(Dictionary<string, string> headers)
    {
        if (string.IsNullOrEmpty(_token)) return true;
        string provided;
        if (!headers.TryGetValue("X-Step-Token", out provided) || string.IsNullOrEmpty(provided)) return false;
        return FixedTimeEquals(_token, provided.Trim());
    }

    private static bool FixedTimeEquals(string a, string b)
    {
        using (SHA256 sha = SHA256.Create())
        {
            byte[] ha = sha.ComputeHash(Encoding.UTF8.GetBytes(a ?? ""));
            byte[] hb = sha.ComputeHash(Encoding.UTF8.GetBytes(b ?? ""));
            int diff = 0;
            for (int i = 0; i < ha.Length; i++) diff |= ha[i] ^ hb[i];
            return diff == 0;
        }
    }

    private static bool IsExpectedContentType(string headerVal, string expected)
    {
        if (string.IsNullOrWhiteSpace(headerVal)) return false;
        int semi = headerVal.IndexOf(';');
        string media = (semi >= 0 ? headerVal.Substring(0, semi) : headerVal).Trim();
        return string.Equals(media, expected, StringComparison.OrdinalIgnoreCase);
    }

    private static bool ParseHostHeader(string hostHeader, out string host, out int port)
    {
        host = "";
        port = -1;
        if (string.IsNullOrWhiteSpace(hostHeader)) return false;
        string s = hostHeader.Trim();
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (c <= 32 || c == '/' || c == '\\' || c == '@') return false;
        }
        if (s[0] == '[')
        {
            int end = s.IndexOf(']');
            if (end <= 1) return false;
            host = s.Substring(1, end - 1);
            if (end + 1 < s.Length)
            {
                if (s[end + 1] != ':') return false;
                string pStr = s.Substring(end + 2);
                int p;
                if (!int.TryParse(pStr, NumberStyles.None, CultureInfo.InvariantCulture, out p) || p < 1 || p > 65535) return false;
                port = p;
            }
            return true;
        }
        int colon = s.IndexOf(':');
        if (colon >= 0)
        {
            if (s.IndexOf(':', colon + 1) >= 0) return false;
            host = s.Substring(0, colon);
            string pStr = s.Substring(colon + 1);
            int p;
            if (!int.TryParse(pStr, NumberStyles.None, CultureInfo.InvariantCulture, out p) || p < 1 || p > 65535) return false;
            port = p;
        }
        else
        {
            host = s;
        }
        return !string.IsNullOrEmpty(host);
    }

    private static bool ValidateHostHeader(Dictionary<string, string> headers, out string reqHost, out int reqPort, out int errCode, out string errMsg)
    {
        reqHost = "";
        reqPort = -1;
        errCode = 0;
        errMsg = "";
        string hostHeader;
        if (!headers.TryGetValue("Host", out hostHeader) || string.IsNullOrWhiteSpace(hostHeader))
        {
            errCode = 400;
            errMsg = "Missing Host header";
            return false;
        }
        if (!ParseHostHeader(hostHeader, out reqHost, out reqPort))
        {
            errCode = 400;
            errMsg = "Invalid Host header";
            return false;
        }
        if (string.Equals(reqHost, "localhost", StringComparison.OrdinalIgnoreCase) ||
            reqHost == "127.0.0.1" ||
            reqHost == "::1")
        {
            return true;
        }
        HashSet<string> allowedIps = GetLocalPrivateIps();
        if (IsPrivateIPv4(reqHost) && allowedIps.Contains(reqHost))
        {
            return true;
        }
        errCode = 403;
        errMsg = "Host not allowed";
        return false;
    }

    private static bool IsSameOrigin(string originHeader, string reqHost, int reqPort)
    {
        if (string.IsNullOrEmpty(originHeader)) return false;
        if (string.Equals(originHeader, "null", StringComparison.OrdinalIgnoreCase)) return false;
        Uri uri;
        if (!Uri.TryCreate(originHeader, UriKind.Absolute, out uri)) return false;
        if (!string.Equals(uri.Scheme, "http", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        string origHost = (uri.Host ?? "").Trim('[', ']');
        int hostPort = reqPort > 0 ? reqPort : (string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase) ? 443 : 80);
        return string.Equals(origHost, reqHost, StringComparison.OrdinalIgnoreCase) && uri.Port == hostPort;
    }

    private static string NormalizeUrlPath(string decodedPath)
    {
        if (string.IsNullOrEmpty(decodedPath)) return null;
        for (int i = 0; i < decodedPath.Length; i++)
        {
            if (decodedPath[i] < 32) return null;
        }
        string slashed = decodedPath.Replace('\\', '/');
        if (!slashed.StartsWith("/")) return null;
        string[] rawSegs = slashed.Split('/');
        List<string> stack = new List<string>();
        foreach (string seg in rawSegs)
        {
            if (seg.Length == 0 || seg == ".") continue;
            if (seg.IndexOf(':') >= 0) return null;
            if (seg == "..")
            {
                if (stack.Count == 0) return null;
                stack.RemoveAt(stack.Count - 1);
            }
            else
            {
                stack.Add(seg);
            }
        }
        return "/" + string.Join("/", stack.ToArray());
    }

    private void HandleApiInfo(NetworkStream stream, bool headOnly)
    {
        string[] ips = GetLanIps();
        StringBuilder sb = new StringBuilder();
        sb.Append("{\"ok\":true,\"version\":\"v14\",\"port\":");
        sb.Append(_port);
        sb.Append(",\"allowUpload\":");
        sb.Append(_allowUpload ? "true" : "false");
        sb.Append(",\"tokenRequired\":");
        sb.Append(string.IsNullOrEmpty(_token) ? "false" : "true");
        sb.Append(",\"lanIps\":[");
        for (int i = 0; i < ips.Length; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append('"').Append(JsonEscape(ips[i])).Append('"');
        }
        sb.Append("]}");
        SendBytes(stream, 200, "OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(sb.ToString()), true, headOnly);
    }

    private void HandleApiModels(NetworkStream stream, bool headOnly)
    {
        List<FileInfo> files = new List<FileInfo>();
        try
        {
            if (Directory.Exists(_modelsDir))
            {
                CollectModelFiles(_modelsDir, files, 0);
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

    private static void CollectModelFiles(string dir, List<FileInfo> results, int depth)
    {
        if (depth > MaxModelScanDepth) return;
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
            try
            {
                if ((File.GetAttributes(sd) & FileAttributes.ReparsePoint) != 0) continue;
            }
            catch { continue; }
            CollectModelFiles(sd, results, depth + 1);
        }
    }

    private void AtomicReplace(string tempPath, string destPath)
    {
        lock (_fileWriteLock)
        {
            if (File.Exists(destPath)) File.Replace(tempPath, destPath, null);
            else File.Move(tempPath, destPath);
        }
    }

    private string GetCanonicalModelRel(string modelFull)
    {
        string basePrefix = _modelsDir.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        string full = Path.GetFullPath(modelFull);
        if (!full.StartsWith(basePrefix, StringComparison.OrdinalIgnoreCase)) return null;
        return full.Substring(basePrefix.Length).Replace('\\', '/');
    }

    private void HandleApiUpload(NetworkStream stream, Dictionary<string, string> queryParams, Dictionary<string, string> headers, byte[] headerBuf, int bodyStart, int leftoverLen)
    {
        if (!_allowUpload)
        {
            SendJson(stream, 403, "Forbidden", "{\"ok\":false,\"error\":\"当前服务已禁用网页上传，请直接把文件放入 models 文件夹\"}");
            return;
        }

        string rawName = GetQueryValue(queryParams, "name");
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
            long.TryParse(clStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out contentLength);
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
            AtomicReplace(tempPath, targetPath);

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
            Console.WriteLine("[ERROR] Upload failed: " + ex.Message);
            SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"上传保存失败，请稍后重试或查看服务端控制台\"}");
        }
    }

    private void HandleApiCacheGet(NetworkStream stream, Dictionary<string, string> queryParams, bool headOnly)
    {
        string rel = GetQueryValue(queryParams, "path");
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
        string canonicalRel = GetCanonicalModelRel(modelFull);
        if (canonicalRel == null)
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Model not found\"}");
            return;
        }
        FileInfo fi = new FileInfo(modelFull);
        long mtimeMs = ToUnixMs(fi.LastWriteTimeUtc);
        long cacheSize = 0;
        if (!TryGetValidCacheSize(canonicalRel, mtimeMs, fi.Length, out cacheSize))
        {
            SendJson(stream, 404, "Not Found", "{\"error\":\"Cache miss\"}");
            return;
        }
        string cacheFile = Path.Combine(_cacheDir, ComputeHash(canonicalRel) + ".svcache");
        StreamFile(stream, cacheFile, "application/octet-stream", true, headOnly);
    }

    private static bool IsValidSvc1File(string filePath, long fileLength)
    {
        if (fileLength <= 8) return false;
        using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            byte[] hdr = new byte[9];
            int total = 0;
            while (total < hdr.Length)
            {
                int n = fs.Read(hdr, total, hdr.Length - total);
                if (n <= 0) break;
                total += n;
            }
            if (total < 9) return false;
            if (hdr[0] != 0x53 || hdr[1] != 0x56 || hdr[2] != 0x43 || hdr[3] != 0x31) return false;
            uint jsonLen = (uint)(hdr[4] | (hdr[5] << 8) | (hdr[6] << 16) | (hdr[7] << 24));
            if (jsonLen == 0 || jsonLen > MaxSvc1JsonBytes) return false;
            long jsonPadLen = (((long)jsonLen + 3L) & ~3L);
            if (8L + jsonPadLen > fileLength) return false;
            if (hdr[8] != 0x7B) return false;
            return true;
        }
    }

    private void HandleApiCachePost(NetworkStream stream, Dictionary<string, string> queryParams, Dictionary<string, string> headers, byte[] headerBuf, int bodyStart, int leftoverLen)
    {
        string rel = GetQueryValue(queryParams, "path");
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
        string canonicalRel = GetCanonicalModelRel(modelFull);
        if (canonicalRel == null)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid path\"}");
            return;
        }
        FileInfo fi = new FileInfo(modelFull);
        long mtimeMs = ToUnixMs(fi.LastWriteTimeUtc);
        long reqMtime = -1;
        string mtimeStr = GetQueryValue(queryParams, "mtime");
        if (string.IsNullOrWhiteSpace(mtimeStr) ||
            !long.TryParse(mtimeStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out reqMtime) ||
            reqMtime <= 0)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Missing or invalid mtime\"}");
            return;
        }
        if (reqMtime != mtimeMs)
        {
            SendJson(stream, 409, "Conflict", "{\"ok\":false,\"error\":\"Model updated\"}");
            return;
        }

        long contentLength = -1;
        string clStr;
        if (headers.TryGetValue("Content-Length", out clStr))
        {
            long.TryParse(clStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out contentLength);
        }
        if (contentLength <= 8)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid cache size\"}");
            return;
        }
        if (contentLength > _maxCacheBytes)
        {
            SendJson(stream, 413, "Payload Too Large", "{\"ok\":false,\"error\":\"Cache exceeds limit\"}");
            return;
        }

        string expect;
        if (headers.TryGetValue("Expect", out expect) && expect.IndexOf("100-continue", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            byte[] cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
            stream.Write(cont, 0, cont.Length);
        }

        if (!Directory.Exists(_cacheDir)) Directory.CreateDirectory(_cacheDir);
        string hash = ComputeHash(canonicalRel);
        string cacheFile = Path.Combine(_cacheDir, hash + ".svcache");
        string metaFile = Path.Combine(_cacheDir, hash + ".meta");
        string tempPath = cacheFile + ".tmp_" + Guid.NewGuid().ToString("N");
        string metaTempPath = metaFile + ".tmp_" + Guid.NewGuid().ToString("N");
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
            if (!IsValidSvc1File(tempPath, contentLength))
            {
                try { File.Delete(tempPath); } catch { }
                SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid SVC1 header\"}");
                return;
            }
            File.WriteAllText(metaTempPath, mtimeMs.ToString(CultureInfo.InvariantCulture) + "|" + fi.Length.ToString(CultureInfo.InvariantCulture), Encoding.ASCII);
            lock (_fileWriteLock)
            {
                if (File.Exists(cacheFile)) File.Replace(tempPath, cacheFile, null);
                else File.Move(tempPath, cacheFile);
                if (File.Exists(metaFile)) File.Replace(metaTempPath, metaFile, null);
                else File.Move(metaTempPath, metaFile);
            }
            SendJson(stream, 200, "OK", "{\"ok\":true,\"size\":" + contentLength.ToString(CultureInfo.InvariantCulture) + "}");
        }
        catch (Exception ex)
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            try { if (File.Exists(metaTempPath)) File.Delete(metaTempPath); } catch { }
            Console.WriteLine("[ERROR] Cache write failed: " + ex.Message);
            SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"缓存保存失败\"}");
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

    private void HandleApiNotesGet(NetworkStream stream, Dictionary<string, string> queryParams, bool headOnly)
    {
        string rel = GetQueryValue(queryParams, "path");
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
        string canonicalRel = GetCanonicalModelRel(modelFull);
        if (canonicalRel == null)
        {
            SendJson(stream, 404, "Not Found", "{\"ok\":false,\"error\":\"Model not found\"}");
            return;
        }
        string noteFile = Path.Combine(_notesDir, ComputeHash(canonicalRel) + ".json");
        if (!File.Exists(noteFile))
        {
            byte[] empty = Encoding.UTF8.GetBytes("{\"ok\":true,\"measures\":[],\"pins\":[]}");
            SendBytes(stream, 200, "OK", "application/json; charset=utf-8", empty, true, headOnly);
            return;
        }
        StreamFile(stream, noteFile, "application/json; charset=utf-8", true, headOnly);
    }

    private static bool TryGetAsArray(object obj, out object[] items)
    {
        items = null;
        if (obj == null) return false;
        object[] arr = obj as object[];
        if (arr != null)
        {
            items = arr;
            return true;
        }
        ArrayList list = obj as ArrayList;
        if (list != null)
        {
            items = list.ToArray();
            return true;
        }
        return false;
    }

    private static bool TryGetFiniteDouble(object obj, out double val)
    {
        val = 0;
        if (obj == null || obj is bool) return false;
        if (obj is int) { val = (int)obj; return true; }
        if (obj is long) { val = (long)obj; return true; }
        if (obj is decimal)
        {
            val = Convert.ToDouble((decimal)obj, CultureInfo.InvariantCulture);
            return !double.IsNaN(val) && !double.IsInfinity(val);
        }
        if (obj is double)
        {
            val = (double)obj;
            return !double.IsNaN(val) && !double.IsInfinity(val);
        }
        if (obj is float)
        {
            val = (float)obj;
            return !double.IsNaN(val) && !double.IsInfinity(val);
        }
        return false;
    }

    private static bool TryValidateVec3(object obj, out double[] vec)
    {
        vec = null;
        object[] arr;
        if (!TryGetAsArray(obj, out arr) || arr.Length != 3) return false;
        double[] res = new double[3];
        for (int i = 0; i < 3; i++)
        {
            if (!TryGetFiniteDouble(arr[i], out res[i])) return false;
        }
        vec = res;
        return true;
    }

    private static bool TryReadOptionalString(Dictionary<string, object> dict, string key, int maxLen, out string val)
    {
        val = "";
        object raw;
        if (!dict.TryGetValue(key, out raw) || raw == null) return true;
        string s = raw as string;
        if (s == null || s.Length > maxLen) return false;
        val = s;
        return true;
    }

    private static bool TryReadOptionalId(Dictionary<string, object> dict, out object cleanId)
    {
        cleanId = null;
        object raw;
        if (!dict.TryGetValue("id", out raw) || raw == null) return true;
        double num;
        if (TryGetFiniteDouble(raw, out num))
        {
            cleanId = num;
            return true;
        }
        string s = raw as string;
        if (s != null && s.Length <= 100)
        {
            cleanId = s;
            return true;
        }
        return false;
    }

    private bool TryValidateAndNormalizeNotes(string rawJson, out string normalizedJson, out string errMsg)
    {
        normalizedJson = null;
        errMsg = "Invalid JSON";
        JavaScriptSerializer ser = new JavaScriptSerializer();
        ser.MaxJsonLength = (int)_maxNotesBytes;
        ser.RecursionLimit = 16;

        object parsed;
        try
        {
            parsed = ser.DeserializeObject(rawJson);
        }
        catch
        {
            errMsg = "Invalid JSON";
            return false;
        }

        Dictionary<string, object> root = parsed as Dictionary<string, object>;
        if (root == null)
        {
            errMsg = "Notes payload must be a JSON object";
            return false;
        }

        string updatedAt;
        if (!TryReadOptionalString(root, "updatedAt", 64, out updatedAt))
        {
            errMsg = "Invalid updatedAt";
            return false;
        }
        string modelName;
        if (!TryReadOptionalString(root, "modelName", MaxNoteStringLen, out modelName))
        {
            errMsg = "Invalid modelName";
            return false;
        }

        List<Dictionary<string, object>> cleanMeasures = new List<Dictionary<string, object>>();
        object measuresRaw;
        if (root.TryGetValue("measures", out measuresRaw) && measuresRaw != null)
        {
            object[] measuresArr;
            if (!TryGetAsArray(measuresRaw, out measuresArr))
            {
                errMsg = "measures must be an array";
                return false;
            }
            if (measuresArr.Length > MaxNoteItems)
            {
                errMsg = "Too many measures (max 200)";
                return false;
            }
            for (int i = 0; i < measuresArr.Length; i++)
            {
                Dictionary<string, object> item = measuresArr[i] as Dictionary<string, object>;
                if (item == null) { errMsg = "Invalid measure item"; return false; }

                object cid;
                string title, val, note, actual;
                double[] pA, pB;
                object pARaw, pBRaw;
                if (!TryReadOptionalId(item, out cid) ||
                    !TryReadOptionalString(item, "title", MaxNoteStringLen, out title) ||
                    !TryReadOptionalString(item, "val", MaxNoteStringLen, out val) ||
                    !TryReadOptionalString(item, "note", MaxNoteStringLen, out note) ||
                    !TryReadOptionalString(item, "actual", MaxNoteStringLen, out actual) ||
                    !item.TryGetValue("pA", out pARaw) || !TryValidateVec3(pARaw, out pA) ||
                    !item.TryGetValue("pB", out pBRaw) || !TryValidateVec3(pBRaw, out pB))
                {
                    errMsg = "Invalid measure schema";
                    return false;
                }

                Dictionary<string, object> clean = new Dictionary<string, object>();
                if (cid != null) clean["id"] = cid;
                clean["title"] = title;
                clean["val"] = val;
                clean["note"] = note;
                clean["actual"] = actual;
                clean["pA"] = pA;
                clean["pB"] = pB;
                cleanMeasures.Add(clean);
            }
        }

        List<Dictionary<string, object>> cleanPins = new List<Dictionary<string, object>>();
        object pinsRaw;
        if (root.TryGetValue("pins", out pinsRaw) && pinsRaw != null)
        {
            object[] pinsArr;
            if (!TryGetAsArray(pinsRaw, out pinsArr))
            {
                errMsg = "pins must be an array";
                return false;
            }
            if (pinsArr.Length > MaxNoteItems)
            {
                errMsg = "Too many pins (max 200)";
                return false;
            }
            for (int i = 0; i < pinsArr.Length; i++)
            {
                Dictionary<string, object> item = pinsArr[i] as Dictionary<string, object>;
                if (item == null) { errMsg = "Invalid pin item"; return false; }

                object cid;
                string partName, text;
                double[] local;
                object localRaw;
                if (!TryReadOptionalId(item, out cid) ||
                    !TryReadOptionalString(item, "partName", MaxNoteStringLen, out partName) ||
                    !TryReadOptionalString(item, "text", MaxNoteStringLen, out text) ||
                    !item.TryGetValue("local", out localRaw) || !TryValidateVec3(localRaw, out local))
                {
                    errMsg = "Invalid pin schema";
                    return false;
                }

                Dictionary<string, object> clean = new Dictionary<string, object>();
                if (cid != null) clean["id"] = cid;
                clean["partName"] = partName;
                clean["text"] = text;
                clean["local"] = local;
                cleanPins.Add(clean);
            }
        }

        Dictionary<string, object> outObj = new Dictionary<string, object>();
        outObj["ok"] = true;
        if (!string.IsNullOrEmpty(updatedAt)) outObj["updatedAt"] = updatedAt;
        if (!string.IsNullOrEmpty(modelName)) outObj["modelName"] = modelName;
        outObj["measures"] = cleanMeasures;
        outObj["pins"] = cleanPins;

        normalizedJson = ser.Serialize(outObj);
        return true;
    }

    private void HandleApiNotesPost(NetworkStream stream, Dictionary<string, string> queryParams, Dictionary<string, string> headers, byte[] headerBuf, int bodyStart, int leftoverLen)
    {
        string rel = GetQueryValue(queryParams, "path");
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
        string canonicalRel = GetCanonicalModelRel(modelFull);
        if (canonicalRel == null)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid path\"}");
            return;
        }
        long contentLength = -1;
        string clStr;
        if (headers.TryGetValue("Content-Length", out clStr))
        {
            long.TryParse(clStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out contentLength);
        }
        if (contentLength <= 0)
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid notes size\"}");
            return;
        }
        if (contentLength > _maxNotesBytes)
        {
            SendJson(stream, 413, "Payload Too Large", "{\"ok\":false,\"error\":\"Notes payload exceeds 512 KB\"}");
            return;
        }
        string expect;
        if (headers.TryGetValue("Expect", out expect) && expect.IndexOf("100-continue", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            byte[] cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
            stream.Write(cont, 0, cont.Length);
        }

        byte[] bodyBytes = new byte[(int)contentLength];
        int written = 0;
        if (leftoverLen > 0)
        {
            int take = Math.Min(leftoverLen, bodyBytes.Length);
            Buffer.BlockCopy(headerBuf, bodyStart, bodyBytes, 0, take);
            written += take;
        }

        Stopwatch bodySw = Stopwatch.StartNew();
        try
        {
            while (written < bodyBytes.Length)
            {
                long remMs = NotesReadTimeoutMs - bodySw.ElapsedMilliseconds;
                if (remMs <= 0)
                {
                    SendJson(stream, 408, "Request Timeout", "{\"ok\":false,\"error\":\"Request body timeout\"}");
                    return;
                }
                stream.ReadTimeout = (int)remMs;
                int n = stream.Read(bodyBytes, written, bodyBytes.Length - written);
                if (n <= 0) throw new IOException("连接提前中断");
                written += n;
            }
        }
        catch (IOException)
        {
            if (bodySw.ElapsedMilliseconds >= NotesReadTimeoutMs - 100)
            {
                SendJson(stream, 408, "Request Timeout", "{\"ok\":false,\"error\":\"Request body timeout\"}");
            }
            else
            {
                SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Incomplete body\"}");
            }
            return;
        }
        finally
        {
            stream.ReadTimeout = 30000;
        }

        string raw;
        try
        {
            raw = new UTF8Encoding(false, true).GetString(bodyBytes);
            if (raw.Length > 0 && raw[0] == '\uFEFF') raw = raw.Substring(1);
        }
        catch
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Invalid UTF-8\"}");
            return;
        }

        string normalizedJson;
        string schemaErr;
        if (!TryValidateAndNormalizeNotes(raw, out normalizedJson, out schemaErr))
        {
            SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"" + JsonEscape(schemaErr) + "\"}");
            return;
        }

        if (!Directory.Exists(_notesDir)) Directory.CreateDirectory(_notesDir);
        string noteFile = Path.Combine(_notesDir, ComputeHash(canonicalRel) + ".json");
        string tempPath = noteFile + ".tmp_" + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllText(tempPath, normalizedJson, new UTF8Encoding(false));
            AtomicReplace(tempPath, noteFile);
            SendJson(stream, 200, "OK", "{\"ok\":true}");
        }
        catch (Exception ex)
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            Console.WriteLine("[ERROR] Notes write failed: " + ex.Message);
            SendJson(stream, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"批注保存失败\"}");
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
        string cleaned = (rel ?? "").Replace('\\', '/').TrimStart('/');
        if (string.IsNullOrEmpty(cleaned)) cleaned = "index.html";
        if (cleaned.StartsWith("models/", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(cleaned, "models", StringComparison.OrdinalIgnoreCase) ||
            cleaned.StartsWith("models_cache", StringComparison.OrdinalIgnoreCase) ||
            cleaned.StartsWith("models_notes", StringComparison.OrdinalIgnoreCase))
        {
            SendBytes(stream, 404, "Not Found", "text/plain; charset=utf-8", Encoding.UTF8.GetBytes("404 Not Found"), true, headOnly);
            return;
        }

        string full = null;
        if (StaticWhitelist.Contains(cleaned))
        {
            full = SafeResolve(_rootDir, cleaned);
        }
        else if (cleaned.StartsWith("icons/", StringComparison.OrdinalIgnoreCase))
        {
            string iconRel = cleaned.Substring("icons/".Length);
            string iconsRoot = Path.Combine(_rootDir, "icons");
            string candidate = SafeResolve(iconsRoot, iconRel);
            if (candidate != null && IconExts.Contains(Path.GetExtension(candidate)))
            {
                full = candidate;
            }
        }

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

    private static bool TryParseQuery(string query, out Dictionary<string, string> result)
    {
        result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (string.IsNullOrEmpty(query)) return true;
        try
        {
            string[] pairs = query.Split('&');
            foreach (string p in pairs)
            {
                if (p.Length == 0) continue;
                int eq = p.IndexOf('=');
                if (eq < 0)
                {
                    Uri.UnescapeDataString(p.Replace('+', ' '));
                    continue;
                }
                string k = Uri.UnescapeDataString(p.Substring(0, eq).Replace('+', ' '));
                string v = Uri.UnescapeDataString(p.Substring(eq + 1).Replace('+', ' '));
                if (!result.ContainsKey(k)) result[k] = v;
            }
            return true;
        }
        catch
        {
            result = null;
            return false;
        }
    }

    private static string GetQueryValue(Dictionary<string, string> queryParams, string key)
    {
        string v;
        if (queryParams != null && queryParams.TryGetValue(key, out v)) return v;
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
            case ".webp": return "image/webp";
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
    Add-Type -TypeDefinition $CSharpSource -Language CSharp -ReferencedAssemblies @("System.Web.Extensions")
}

$server = New-Object StepLanServer($Root, $ModelsDir, $Port, $AllowUpload, $Token)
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
$tokenSuffix = ""
if (-not [string]::IsNullOrWhiteSpace($Token)) {
    $tokenSuffix = "?token=$([Uri]::EscapeDataString($Token.Trim()))"
}
Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  STEP 3D 局域网共用模型库已启动 (v14 · 数据不出厂)" -ForegroundColor Green
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  本机访问 : http://localhost:$Port/$tokenSuffix" -ForegroundColor White
if ($lanIps.Length -gt 0) {
    foreach ($ip in $lanIps) {
        Write-Host "  车间手机 : http://${ip}:$Port/$tokenSuffix" -ForegroundColor Yellow
    }
} else {
    Write-Host "  车间手机 : 未检测到局域网 IP，请确认电脑已连接工厂 Wi-Fi / 网线" -ForegroundColor Yellow
}
Write-Host "  模型目录 : $ModelsDir" -ForegroundColor Gray
Write-Host "  网页上传 : $(if ($AllowUpload) { '已开启' } else { '已关闭（仅读取 models 目录）' })" -ForegroundColor Gray
Write-Host "  写入令牌 : $(if (-not [string]::IsNullOrWhiteSpace($Token)) { '已启用（写接口需携带 X-Step-Token；首次打开请使用含 ?token= 的地址）' } else { '未启用（兼容默认局域网免令牌用法）' })" -ForegroundColor Gray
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
    Start-Process "http://localhost:$Port/$tokenSuffix"
}

try {
    while ($true) {
        Start-Sleep -Seconds 1
    }
} finally {
    $server.Stop()
    Write-Host "服务已停止。" -ForegroundColor Gray
}
