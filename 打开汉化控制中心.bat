@echo off
chcp 65001 >nul
cd /d "%~dp0"
title White Knuckle 汉化控制中心
echo 正在启动本地汉化控制中心，请稍候...
start "" /b cmd /c "ping -n 2 127.0.0.1 >nul & start http://127.0.0.1:3488"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0manager\server.ps1" -Port 3488
pause
