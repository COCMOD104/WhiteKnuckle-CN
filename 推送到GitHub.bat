@echo off
chcp 65001 >nul
cd /d "%~dp0"
title 推送 WhiteKnuckle-CN 到 GitHub
echo 正在推送到 https://github.com/COCMOD104/WhiteKnuckle-CN ...
echo 如弹出 GitHub 登录窗，点 Sign in with your browser 确认授权即可（仅首次需要）。
echo.
git push -u origin main
echo.
pause
