@echo off
rem Double-click to start the head node. Administrator is not required.
powershell -NoProfile -ExecutionPolicy Bypass -NoExit -File "%~dp0start-head.ps1" %*
