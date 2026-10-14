' Starts Brother Scan Key without a console window.
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = """" & CreateObject("WScript.Shell").ExpandEnvironmentStrings("%windir%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\BrotherScanKey.ps1"""
CreateObject("WScript.Shell").Run cmd, 0, False
