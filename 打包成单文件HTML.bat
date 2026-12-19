@echo off
chcp 65001 >nul
title 打包为真·单文件离线 HTML (v6 装配体命名与中文解码版)
echo ========================================================
echo   正在把 index.html 和 libs/ 合并为单个独立 HTML 文件...
echo ========================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0build_singlefile.ps1"
echo.
pause
