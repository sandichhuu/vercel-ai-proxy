@echo off
setlocal
cd /d "%~dp0"

where bun >nul 2>nul
if errorlevel 1 ( echo [build] ERROR: bun not found in PATH. & exit /b 1 )
where dmd >nul 2>nul
if errorlevel 1 ( echo [build] ERROR: dmd not found in PATH. & exit /b 1 )

echo [build] Cleaning release output...
if exist release\web rmdir /s /q release\web
if exist release\app rmdir /s /q release\app
if exist temp\build\app-obj rmdir /s /q temp\build\app-obj
mkdir release\web release\app temp\build\app-obj
if errorlevel 1 ( echo [build] ERROR: cannot create output directories. & exit /b 1 )

echo [build] Building web...
pushd web
call bun install --frozen-lockfile
if errorlevel 1 ( popd & echo [build] FAILED: bun install & exit /b 1 )
call bun build index.ts --target=bun --outdir=..\release\web --minify
if errorlevel 1 ( popd & echo [build] FAILED: bun build & exit /b 1 )
popd
if not exist release\web\index.js ( echo [build] FAILED: release\web\index.js missing & exit /b 1 )

echo [build] Building app (betterC)...
dmd -betterC -O -release -inline -w -od=temp\build\app-obj -of=release\app\app.exe app\source\app.d app\source\config.d app\source\protocol.d app\source\ws_client.d app\source\upstream.d app\source\relay.d app\source\sync.d app\source\buffers.d app\source\winhttp_defs.d app\source\win32_defs.d -Lwinhttp.lib
if errorlevel 1 ( echo [build] FAILED: dmd & exit /b 1 )
if not exist release\app\app.exe ( echo [build] FAILED: app.exe missing & exit /b 1 )

echo [build] OK: release\web and release\app\app.exe
exit /b 0
