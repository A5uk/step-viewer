$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$libs = Join-Path $root "libs"

$req = @("three.module.js", "OrbitControls.js", "occt-import-js.js", "occt-import-js.wasm")
foreach ($f in $req) {
    $p = Join-Path $libs $f
    if (-not (Test-Path $p)) {
        Write-Host "[错误] 缺少文件: libs\$f" -ForegroundColor Red
        Write-Host "请把 libs 文件夹放在当前目录下再运行！" -ForegroundColor Yellow
        exit 1
    }
}

$eggPath = Join-Path $root "egg-data.js"
if (-not (Test-Path $eggPath)) {
    Write-Host "[错误] 缺少文件: egg-data.js" -ForegroundColor Red
    Write-Host "请把 egg-data.js 放在当前目录下再运行！" -ForegroundColor Yellow
    exit 1
}

Write-Host "1/5 读取并编码 Three.js..." -ForegroundColor Cyan
$threeBytes = [System.IO.File]::ReadAllBytes((Join-Path $libs "three.module.js"))
$threeB64 = [Convert]::ToBase64String($threeBytes)
$threeDataUrl = "data:text/javascript;base64,$threeB64"

Write-Host "2/5 读取并内联 OrbitControls.js..." -ForegroundColor Cyan
$orbitText = [System.IO.File]::ReadAllText((Join-Path $libs "OrbitControls.js"), [System.Text.Encoding]::UTF8)
$orbitText = $orbitText -replace "from\s+['""]three['""]", "from '$threeDataUrl'"
$orbitB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($orbitText))
$orbitDataUrl = "data:text/javascript;base64,$orbitB64"

Write-Host "3/5 读取并编码 occt-import-js 核心与 WASM..." -ForegroundColor Cyan
$occtJsB64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $libs "occt-import-js.js")))
$wasmB64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $libs "occt-import-js.wasm")))

Write-Host "4/5 读取彩蛋模型数据 egg-data.js..." -ForegroundColor Cyan
$eggJs = [System.IO.File]::ReadAllText($eggPath, [System.Text.Encoding]::UTF8).TrimEnd()

Write-Host "5/5 生成单文件 STEP查看器_独立版.html..." -ForegroundColor Cyan
$html = [System.IO.File]::ReadAllText((Join-Path $root "index.html"), [System.Text.Encoding]::UTF8)

$html = [System.Text.RegularExpressions.Regex]::Replace($html, '<!-- __IMPORTMAP_BLOCK_START__ -->[\s\S]*?<!-- __IMPORTMAP_BLOCK_END__ -->', '')
$html = $html -replace '<link rel="manifest" href="./manifest.json" />', ''

$inlineBlock = @"
  <script>
    window.__INLINE_THREE_URL__ = "$threeDataUrl";
    window.__INLINE_ORBIT_URL__ = "$orbitDataUrl";
    window.__INLINE_WASM_B64__ = "$wasmB64";
  </script>
  <script src="data:text/javascript;base64,$occtJsB64"></script>
"@

$html = [System.Text.RegularExpressions.Regex]::Replace($html, '<!-- __OCCT_SCRIPT_START__ -->[\s\S]*?<!-- __OCCT_SCRIPT_END__ -->', '')
$html = $html.Replace('<!-- __INLINE_LIBS_PLACEHOLDER__ -->', $inlineBlock)

$eggPattern = '<!-- __EGG_DATA_START__ -->[\s\S]*?<!-- __EGG_DATA_END__ -->'
$eggMatch = [System.Text.RegularExpressions.Regex]::Match($html, $eggPattern)
if (-not $eggMatch.Success) {
    Write-Host "[错误] index.html 中未找到 __EGG_DATA_START__/__EGG_DATA_END__ 标记块！" -ForegroundColor Red
    exit 1
}
$eggInlineBlock = "<script>`r`n$eggJs`r`n  </script>"
$html = $html.Replace($eggMatch.Value, $eggInlineBlock)

$outPath = Join-Path $root "STEP查看器_独立版.html"
[System.IO.File]::WriteAllText($outPath, $html, [System.Text.Encoding]::UTF8)

$mb = [math]::Round((Get-Item $outPath).Length / 1MB, 2)
Write-Host ""
Write-Host "========================================================" -ForegroundColor Green
Write-Host "  打包成功！已生成: STEP查看器_独立版.html ($mb MB)" -ForegroundColor Green
Write-Host "  直接双击打开，按 Ctrl+D 收藏到浏览器即可永久离线使用！" -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Green
