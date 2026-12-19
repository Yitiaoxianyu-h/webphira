# Phira Web build script
# Usage: powershell -ExecutionPolicy Bypass -File .\build.ps1
# All paths are computed at runtime so the script stays ASCII-only.

$ErrorActionPreference = "Continue"

$webDir = $PSScriptRoot
$root = Split-Path -Parent $webDir
$pkgDir = Join-Path $webDir "pkg"
$toolsDir = Join-Path $root "tools"

# --- 本机 Rust 环境（该目录存在时才生效，否则沿用系统已有的 PATH/环境变量）---
$localRust = "D:\Rust"
if (Test-Path -LiteralPath $localRust) {
    # cargo 注册表可能在 cargo/ 或隐藏目录 .cargo/，优先使用已有缓存的那个；
    # cargo.exe 本身在 cargo\bin（或 .cargo\bin），必须加入 PATH 才能找到。
    $cargoHome = Join-Path $localRust "cargo"
    if (-not (Test-Path -LiteralPath (Join-Path $cargoHome "registry"))) {
        $hiddenCargo = Join-Path $localRust ".cargo"
        if (Test-Path -LiteralPath $hiddenCargo) { $cargoHome = $hiddenCargo }
    }
    $env:CARGO_HOME = $cargoHome
    $env:RUSTUP_HOME = Join-Path $localRust "rustup"
    $env:RUSTUP_TOOLCHAIN = "stable-x86_64-pc-windows-gnu"
    $env:TMP = Join-Path $localRust "tmp"
    $env:TEMP = $env:TMP
    New-Item -ItemType Directory -Force -Path $env:TMP | Out-Null
    # 顺序：后加入的在 PATH 最前。rustc 的 gnu 目标需要链接 -lgcc_eh，
    # 旧的 mingw 8.1 才提供该库（w64devkit 没有），所以 mingw 可用时优先；
    # 只有找不到 mingw 时才回退到 w64devkit。
    foreach ($bin in @(".toolchain\w64devkit\bin", "cargo\bin", ".cargo\bin", "mingw\mingw64\bin")) {
        $dir = Join-Path $localRust $bin
        if (Test-Path -LiteralPath $dir) { $env:PATH = $dir + ";" + $env:PATH }
    }
}

# wasm-bindgen：优先使用仓库内 tools/ 或同级 tools/ 下的预编译目录，否则用 PATH 上已安装的。
# 注意：必须逐个候选目录确认 wasm-bindgen.exe 真的在里面。之前用
# `Get-ChildItem -Path @(...) -Filter "wasm-bindgen-*"` 的写法在本机上没匹配到，
# 而命令不存在时 `$LASTEXITCODE` 仍保留上一步 cargo 的 0，导致构建「静默跳过」
# 了 wasm-bindgen 这一整步 —— 之后 pkg 里还是旧 wasm，排查了很久。
$bindgenDirs = @()
foreach ($base in @($toolsDir, (Join-Path (Split-Path -Parent $root) "tools"), $localRust)) {
    if (Test-Path -LiteralPath $base) {
        # 允许目录里再嵌一层（预编译 release 包通常就是 wasm-bindgen-<ver>/wasm-bindgen-<ver>-<target>/）
        Get-ChildItem -LiteralPath $base -Recurse -Directory -Filter "wasm-bindgen-*" -ErrorAction SilentlyContinue |
            ForEach-Object {
                if (Test-Path -LiteralPath (Join-Path $_.FullName "wasm-bindgen.exe")) { $bindgenDirs += $_.FullName }
            }
    }
}
$wasmBindgenDir = $bindgenDirs | Where-Object { Test-Path -LiteralPath (Join-Path $_ "wasm-bindgen.exe") } | Select-Object -First 1
if ($wasmBindgenDir) { $env:PATH = $wasmBindgenDir + ";" + $env:PATH }

if (-not (Get-Command wasm-bindgen -ErrorAction SilentlyContinue)) {
    throw "wasm-bindgen not found. Put the prebuilt wasm-bindgen-<version> directory under tools/, or install it with 'cargo install wasm-bindgen-cli'."
}

# Python：只用 D 盘上的解释器；找不到才回退到 PATH
$pythonCandidates = @(
    "D:\python\python.exe",
    "D:\python-our-free-model-main\python-our-free-model-main\backend\.venv\Scripts\python.exe"
)
$python = $pythonCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $python) { $python = "python" }

Set-Location -LiteralPath $root

# 构建产物目录。可用环境变量 CARGO_TARGET_DIR 覆盖。
# 注意：当项目路径包含中文时，mingw gcc 8.1 读取 response file 中的 UTF-8
# 路径会失败（链接阶段报找不到 .o），此时把 CARGO_TARGET_DIR 指到纯 ASCII 路径
# （例如 D:\phira-target）即可。
$targetDir = $env:CARGO_TARGET_DIR
if (-not $targetDir) { $targetDir = Join-Path $root "target" }

# wasm 侧打开批量内存/符号扩展等现代指令：生成的代码更小、跑得更快。
# 这些特性在所有支持 WebGPU 的浏览器里都可用，旧浏览器也能正常解析。
$wasmFeatures = "-C target-feature=+bulk-memory,+mutable-globals,+sign-ext"
if ($env:RUSTFLAGS) {
    $env:RUSTFLAGS = $env:RUSTFLAGS + " " + $wasmFeatures
} else {
    $env:RUSTFLAGS = $wasmFeatures
}

Write-Host "[1/5] cargo build -p phira --target wasm32-unknown-unknown --release"
# `chat` 打开多人联机的聊天框（panel.rs 里 CHAT_ENABLED 由该 feature 决定）。
cargo build -p phira --target wasm32-unknown-unknown --release --no-default-features --features chat --target-dir $targetDir
if ($LASTEXITCODE -ne 0) {
    throw "cargo build failed, exit code: $LASTEXITCODE"
}

Write-Host "[2/4] wasm-bindgen --target web"
$wasmIn = Join-Path $targetDir "wasm32-unknown-unknown\release\phira.wasm"
wasm-bindgen --target web --no-typescript --out-dir web\pkg $wasmIn
if ($LASTEXITCODE -ne 0) {
    throw "wasm-bindgen failed, exit code: $LASTEXITCODE"
}

# 可选压缩：binaryen 的 wasm-opt 通常能再省 20~35% 体积，下载更快、 instantiation 更省内存。
# 未安装时直接跳过，不影响构建成功。
$wasmOpt = Get-Command wasm-opt -ErrorAction SilentlyContinue
if ($wasmOpt) {
    Write-Host "[3/5] wasm-opt -Oz"
    $wasmPath = Join-Path $pkgDir "phira_bg.wasm"
    $tmpWasm = Join-Path $pkgDir "phira_bg.opt.wasm"
    & $wasmOpt.Source "-Oz" $wasmPath -o $tmpWasm
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmpWasm)) {
        Move-Item -LiteralPath $tmpWasm -Destination $wasmPath -Force
    } else {
        Write-Warning "wasm-opt failed, keeping unoptimized wasm"
        if (Test-Path -LiteralPath $tmpWasm) { Remove-Item -LiteralPath $tmpWasm -Force }
    }
} else {
    Write-Host "[3/5] wasm-opt not found, skipping"
}

Write-Host "[4/5] patching web\pkg\phira.js"
$gluePath = Join-Path $pkgDir "phira.js"
if (-not (Test-Path -LiteralPath $gluePath)) {
    throw "missing $gluePath"
}
& $python (Join-Path $toolsDir "patch_glue.py") $gluePath
if ($LASTEXITCODE -ne 0) {
    throw "patch_glue.py failed"
}

$envModule = Join-Path $pkgDir "env.js"
[System.IO.File]::WriteAllText($envModule, "// empty module for the bare env specifier used by wasm-bindgen`nexport {};`n", (New-Object System.Text.UTF8Encoding($false)))

Write-Host "[5/5] copying assets to web\assets"
$assetsDir = Join-Path $root "assets"
$webAssets = Join-Path $webDir "assets"
if (Test-Path -LiteralPath $assetsDir) {
    New-Item -ItemType Directory -Force -Path $webAssets | Out-Null
    Copy-Item -Path (Join-Path $assetsDir "*") -Destination $webAssets -Recurse -Force
} else {
    Write-Warning "assets directory not found: $assetsDir"
}

Write-Host ""
Write-Host "Build complete. Start server with:"
Write-Host "  start.bat    (or: $python serve.py)"
Write-Host "Then open http://localhost:8000/"
