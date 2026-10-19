' Hidden logon launcher for the pxpipe proxy. Window style 0, wait so the
' scheduled task stays alive and RestartOnFailure still applies.
' Updates pxpipe-proxy to latest first (proxy is not running yet, so no file
' lock). Short fetch timeout so an offline logon does not stall the proxy;
' a failed update is ignored and the installed version starts.
Option Explicit
Dim shell, fso, rc, skipUpdate, skipFlag
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
' Local build pinned (e.g. a fix not yet released): %USERPROFILE%\.pxpipe\pin-local
' exists -> skip the @latest update so it is not overwritten. Delete the file
' to resume auto-update.
skipUpdate = fso.FileExists(shell.ExpandEnvironmentStrings("%USERPROFILE%") & "\.pxpipe\pin-local")
' One-shot flag left by task-pxpipe-watchdog.vbs: a restart should bring the
' proxy back in seconds, not wait minutes for npm under paging.
skipFlag = shell.ExpandEnvironmentStrings("%LOCALAPPDATA%\pxpipe-skip-update")
If fso.FileExists(skipFlag) Then
    skipUpdate = True
    On Error Resume Next
    fso.DeleteFile skipFlag
    On Error GoTo 0
End If
If Not skipUpdate Then _
shell.Run "cmd /c ""C:\nvm4w\nodejs\npm.cmd"" i -g pxpipe-proxy@latest --fetch-timeout=15000 --fetch-retries=0 --no-audit --no-fund > ""%TEMP%\pxpipe-update.log"" 2>&1", 0, True
rc = shell.Run("""C:\nvm4w\nodejs\node.exe"" ""C:\nvm4w\nodejs\node_modules\pxpipe-proxy\bin\cli.js""", 0, True)
WScript.Quit rc
