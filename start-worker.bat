@echo off
rem Double-click to start the worker as Administrator (needed for the temporary firewall rule).
rem Optional arguments are passed through, e.g.: start-worker.bat -HeadNodeIp 192.168.1.50 -Threads 4
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0start-worker.ps1\" %*'"
