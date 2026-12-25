@echo off
chcp 65001 >nul
title STEP 3D 局域网共用模型库 (v13)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0启动局域网模型库.ps1" -Port 8080 -OpenBrowser
pause
