@echo off
chcp 65001 >nul
cd /d "%~dp0"
title White Knuckle 汉化一键更新
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0manager\server.ps1" -CliUpdateOnly
echo.
pause
