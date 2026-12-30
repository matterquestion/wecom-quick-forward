Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "node """ & dir & "\server.js"""
sh.CurrentDirectory = dir
sh.Run cmd, 0, False
