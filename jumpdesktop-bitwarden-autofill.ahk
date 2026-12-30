; Jump Desktop + Bitwarden autofill.
; When Jump Desktop's "Mac Credentials" password prompt appears, this
; looks the entry up in Bitwarden and types the password into the dialog.
;
; Security design — ephemeral, session-only:
;   - Uses the Bitwarden CLI (`bw`); requires prior `bw login`.
;   - Master password is piped via stdin — never placed on a command line,
;     never written to disk.
;   - Session key lives in memory only; vault is locked on script exit
;     and via the tray menu's "Lock Vault" option.
;   - Password is sent via SendInput then its variable is cleared.

#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent
SetTitleMatchMode 2

; --- State ---
bwSessionKey := ""
handledWindows := Map()
busy := false
vaultAction := ""

; --- Tray menu ---
A_TrayMenu.Delete()
A_TrayMenu.Add("Lock Vault", LockVault)
A_TrayMenu.Add("Exit", ExitScript)
TraySetIcon("shell32.dll", 48)

; --- Start polling ---
SetTimer(CheckForCredPrompt, 500)

CheckForCredPrompt() {
    global handledWindows, busy, vaultAction
    if busy || vaultAction
        return

    for hwnd, isOpen in handledWindows {
        if !isOpen.Call()
            handledWindows.Delete(hwnd)
    }

    hwnd := WinExist("Mac Credentials ahk_exe JumpClient.exe")
    if !hwnd || handledWindows.Has(hwnd)
        return

    try {
        pid := WinGetPID(hwnd)
        isOpen := WinExist.Bind("Mac Credentials ahk_exe JumpClient.exe ahk_id " hwnd " ahk_pid " pid)
        connection := FindConnection(hwnd, pid)
        if !connection || !isOpen.Call()
            return
        credential := WinGetTitle(connection)
        if !InStr(credential, "@") || InStr(credential, '"')
            return
    } catch TargetError {
        return ; A window disappeared during discovery.
    }

    ; Keep even failed attempts claimed until the original dialog closes.
    handledWindows[hwnd] := isOpen
    request := {cancelled: false, running: false}
    busy := request
    try {
        current := () => !request.cancelled && isOpen.Call()
            && WinExist("ahk_id " connection " ahk_pid " pid) && WinGetTitle(connection) == credential
        Autofill(hwnd, credential, current)
    } catch {
        if !request.cancelled && isOpen.Call()
            TrayTip("Autofill stopped. Reopen the credentials dialog to retry.", "JD-BW AutoFill")
    } finally {
        busy := false
        if vaultAction
            FinishVaultAction()
    }
}

FindConnection(hwnd, pid) {
    ; Qt exposes the user@host on the connection window, not the dialog.
    ; Prefer its owner. Never guess between multiple unrelated sessions.
    owner := DllCall("GetWindow", "ptr", hwnd, "uint", 4, "ptr") ; GW_OWNER
    candidate := 0
    for w in WinGetList("ahk_exe JumpClient.exe ahk_pid " pid) {
        if !InStr(WinGetTitle(w), "@")
            continue
        if w = owner
            return w
        candidate := candidate ? -1 : w
    }
    return candidate > 0 ? candidate : 0
}

Autofill(hwnd, credential, isOpen) {
    global bwSessionKey, vaultAction
    if !bwSessionKey && !UnlockVault(isOpen)
        return

    password := GetBWPassword(credential, isOpen)
    if vaultAction || !isOpen.Call()
        return
    if (password = "") {
        MsgBox("No Bitwarden entry found for: " credential, "JD-BW AutoFill", "Icon!")
        return
    }
    FillCredentials(hwnd, password, isOpen)
}

UnlockVault(isOpen) {
    global bwSessionKey, vaultAction
    status := RunBWCommand("status", isOpen)
    if InStr(status, '"status":"unauthenticated"') {
        MsgBox("Bitwarden CLI is not logged in.`nRun 'bw login' in a terminal first.", "JD-BW AutoFill", "Icon!")
        return false
    }

    loop 3 {
        if vaultAction || !isOpen.Call()
            return false
        ib := InputBox("Enter Bitwarden master password:", "JD-BW AutoFill", "Password w300 h130")
        if (ib.Result != "OK" || ib.Value = "")
            return false

        try {
            key := Trim(RunBWCommand("unlock --raw", isOpen, ib.Value), " `t`r`n")
        } catch BWCommandError {
            key := ""
        } finally {
            ib := ""
        }
        if vaultAction || !isOpen.Call()
            return false
        if (key != "") {
            bwSessionKey := key
            TrayTip("Vault unlocked", "JD-BW AutoFill")
            return true
        }
        if A_Index = 3 {
            MsgBox("Failed to unlock vault after 3 attempts.", "JD-BW AutoFill", "Icon!")
            return false
        }
        if MsgBox("Unlock failed. Try again? (" (3 - A_Index) " attempts left)", "JD-BW AutoFill", "YesNo Icon!") != "Yes"
            return false
    }
}

GetBWPassword(credential, isOpen) {
    ; Only a completed search can authorize the hostname fallback.
    for query in [credential, StrSplit(credential, "@")[2]] {
        json := Trim(RunBWCommand('list items --search "' query '"', isOpen), " `t`r`n")
        if SubStr(json, 1, 1) != "[" || SubStr(json, -1) != "]"
            throw Error("Invalid Bitwarden response")
        password := ParseBWItems(json, credential)
        if (password != "")
            return password
    }
    return ""
}

ParseBWItems(json, credential) {
    ; Find login items (type:1) matching the credential as name or username
    ; Walk through each item object looking for:
    ;   "type":1 (login item, not SSH key etc.)
    ;   "name":"credential" or "username":"credential"
    ;   then grab "password":"..."

    pos := 1
    while (pos := InStr(json, '"type":1', , pos)) {
        ; Find the boundaries of this item (look for next item or end)
        itemStart := Max(1, pos - 500)
        nextItem := InStr(json, '"type":', , pos + 8)
        itemEnd := nextItem ? nextItem : StrLen(json)
        chunk := SubStr(json, itemStart, itemEnd - itemStart)

        ; Check if name or username matches
        hasName := InStr(chunk, '"name":"' credential '"')
        hasUser := InStr(chunk, '"username":"' credential '"')

        if (hasName || hasUser) {
            if RegExMatch(chunk, '"password":"(.*?)"', &pm)
                return pm[1]
        }
        pos += 8
    }
    return ""
}

class BWCommandError extends Error {
}

RunBWCommand(args, isOpen := 0, input := "", timeoutMs := 300000) {
    global bwSessionKey, vaultAction, busy
    if isOpen && (vaultAction || !isOpen.Call())
        throw Error("Request cancelled")

    ; The Chocolatey shim launches bw, which can launch desktop_proxy.
    ; Start suspended so the entire tree belongs to our kill-on-close job
    ; before any helper can run. Never terminate a shared Hello broker.
    job := stdinR := stdinW := stdoutR := stdoutW := stderr := process := thread := 0
    if busy && isOpen
        busy.running := true
    try {
        job := DllCall("CreateJobObjectW", "ptr", 0, "ptr", 0, "ptr")
        limits := Buffer(A_PtrSize = 8 ? 144 : 112, 0)
        NumPut("uint", 0x2000, limits, 16) ; JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if !job || !DllCall("SetInformationJobObject", "ptr", job, "int", 9, "ptr", limits, "uint", limits.Size)
            throw OSError()

        ; Only the child's ends of the pipes are inheritable.
        if !DllCall("CreatePipe", "ptr*", &stdinR, "ptr*", &stdinW, "ptr", 0, "uint", 65536)
            || !DllCall("CreatePipe", "ptr*", &stdoutR, "ptr*", &stdoutW, "ptr", 0, "uint", 0)
            throw OSError()
        stderr := DllCall("CreateFileW", "str", "NUL", "uint", 0x40000000, "uint", 3, "ptr", 0, "uint", 3, "uint", 0, "ptr", 0, "ptr")
        if stderr = -1
            throw OSError()
        for handle in [stdinR, stdoutW, stderr] {
            if !DllCall("SetHandleInformation", "ptr", handle, "uint", 1, "uint", 1)
                throw OSError()
        }

        si := Buffer(A_PtrSize = 8 ? 104 : 68, 0) ; STARTUPINFO
        NumPut("uint", si.Size, si)
        NumPut("uint", 0x100, si, A_PtrSize = 8 ? 60 : 44) ; STARTF_USESTDHANDLES
        NumPut("ptr", stdinR, "ptr", stdoutW, "ptr", stderr, si, si.Size - 3 * A_PtrSize)
        pi := Buffer(2 * A_PtrSize + 8, 0)
        cmd := "bw.exe " args
        previous := EnvGet("BW_SESSION")
        try {
            EnvSet("BW_SESSION", bwSessionKey)
            if !DllCall("CreateProcessW", "ptr", 0, "str", cmd, "ptr", 0, "ptr", 0, "int", true,
                "uint", 0x08000004, "ptr", 0, "ptr", 0, "ptr", si, "ptr", pi)
                throw OSError()
            process := NumGet(pi, 0, "ptr")
            thread := NumGet(pi, A_PtrSize, "ptr")
        } finally {
            EnvSet("BW_SESSION", previous)
        }
        if !DllCall("AssignProcessToJobObject", "ptr", job, "ptr", process) {
            DllCall("TerminateProcess", "ptr", process, "uint", 1)
            throw Error("Cannot supervise Bitwarden")
        }
        DllCall("CloseHandle", "ptr", stdoutW)
        stdoutW := 0
        if DllCall("ResumeThread", "ptr", thread, "int") = -1
            throw OSError()
        if (input != "") {
            bytes := Buffer(StrPut(input, "UTF-8"))
            StrPut(input, bytes, "UTF-8")
            if bytes.Size > 65536 || !DllCall("WriteFile", "ptr", stdinW, "ptr", bytes, "uint", bytes.Size - 1, "uint*", &written := 0, "ptr", 0)
                || written != bytes.Size - 1
                throw Error("Cannot write Bitwarden input")
            bytes := input := ""
        }
        DllCall("CloseHandle", "ptr", stdinW)
        stdinW := 0

        ; Drain while running: a full stdout pipe can otherwise block exit.
        output := Buffer(4096)
        size := 0
        start := DllCall("GetTickCount64", "uint64")
        loop {
            if isOpen && (vaultAction || !isOpen.Call())
                throw Error("Request cancelled")
            if DllCall("GetTickCount64", "uint64") - start >= timeoutMs
                throw Error("Bitwarden timed out")
            done := DllCall("WaitForSingleObject", "ptr", process, "uint", 0) = 0
            if !DllCall("PeekNamedPipe", "ptr", stdoutR, "ptr", 0, "uint", 0, "ptr", 0, "uint*", &available := 0, "ptr", 0)
                && A_LastError != 109 ; ERROR_BROKEN_PIPE
                throw OSError()
            if available {
                if size + available > output.Size
                    output.Size := Max(output.Size * 2, size + available)
                if !DllCall("ReadFile", "ptr", stdoutR, "ptr", output.Ptr + size, "uint", available, "uint*", &count := 0, "ptr", 0)
                    throw OSError()
                size += count
            } else if done
                break
            else
                Sleep(100)
        }
        if !DllCall("GetExitCodeProcess", "ptr", process, "uint*", &code := 0) || code
            throw BWCommandError("Bitwarden command failed")
        return size ? StrGet(output, size, "UTF-8") : ""
    } finally {
        for handle in [job, thread, process, stdinR, stdinW, stdoutR, stdoutW, stderr] {
            if handle && handle != -1
                DllCall("CloseHandle", "ptr", handle)
        }
        if busy && isOpen
            busy.running := false
    }
}

FillCredentials(hwnd, password, isOpen) {
    global vaultAction
    WinActivate(hwnd)
    if !WinWaitActive(hwnd, , 2)
        return
    Sleep(200)
    if vaultAction || !isOpen.Call() || !WinActive(hwnd)
        return
    SendInput("{Raw}" password)
    Sleep(100)
    if !vaultAction && isOpen.Call() && WinActive(hwnd)
        SendInput("{Enter}")
}

LockVault(*) {
    RequestVaultAction("lock")
}

ExitScript(*) {
    RequestVaultAction("exit")
}

RequestVaultAction(action) {
    global busy, vaultAction
    if busy
        busy.cancelled := true
    pending := vaultAction
    if pending != "exit"
        vaultAction := action
    ; Only defer while a worker owns the pipes, not during a modal prompt.
    if !pending && (!busy || !busy.running)
        FinishVaultAction()
}

FinishVaultAction() {
    global bwSessionKey, vaultAction
    try {
        if (bwSessionKey != "") {
            RunBWCommand("lock", 0, "", 15000)
            TrayTip("Vault locked", "JD-BW AutoFill")
        }
    } catch {
        TrayTip("Bitwarden lock failed.", "JD-BW AutoFill")
    } finally {
        bwSessionKey := ""
        if vaultAction = "exit"
            ExitApp()
        vaultAction := ""
    }
}
