#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent
SetTitleMatchMode 2
ListLines false
KeyHistory 0
EnvSet("BW_SESSION", "")
; A parent Win32-OpenSSH session describes its own overlapped handles.
; ssh.exe must rediscover the synchronous pipes created below instead.
if EnvGet("c28fc6f98a2c44abbbd89d6a3037d0d9_POSIX_FD_STATE")
    EnvSet("c28fc6f98a2c44abbbd89d6a3037d0d9_POSIX_FD_STATE")

ssh := A_WinDir "\System32\OpenSSH\ssh.exe"
lan := "nyan@192.168.0.42"
prompt := "Mac Credentials ahk_exe JumpClient.exe"
handledWindows := Map()
busy := exiting := false

A_TrayMenu.Delete()
A_TrayMenu.Add("Unlock Nyan (FileVault)", Start.Bind("unlock"))
A_TrayMenu.Add("Load SSH Keys", Start.Bind("keys"))
A_TrayMenu.Add("Exit", (*) => ExitApp())
OnExit(Stop)

; A live cutover must not act on an already open prompt.
if A_Args.Length && A_Args[1] = "--skip-open" {
    for hwnd in WinGetList(prompt)
        try handledWindows[hwnd] := DialogCheck(hwnd, WinGetPID(hwnd))
}
SetTimer(CheckForCredPrompt, 500)

Stop(*) {
    global exiting
    exiting := true
    ; Let the worker unwind its job, lock and askpass finally blocks.
    return busy
}

DialogCheck(hwnd, pid) => WinExist.Bind(prompt " ahk_id " hwnd " ahk_pid " pid)

CheckForCredPrompt() {
    if busy || exiting
        return
    for hwnd, isOpen in handledWindows {
        if !isOpen.Call()
            handledWindows.Delete(hwnd)
    }
    for hwnd in WinGetList(prompt) {
        if !handledWindows.Has(hwnd) {
            Start("fill", hwnd)
            if handledWindows.Has(hwnd)
                return
        }
    }
}

Start(action, hwnd := 0, *) {
    global busy
    Critical
    if busy || exiting
        return
    busy := true
    Critical "Off"
    current := () => !exiting
    try {
        if action = "keys" {
            LoadKeys(current)
            return
        }
        if action = "unlock" {
            if EnsureKeys(current) {
                probe := Connect(lan, current)
                if Preboot(probe)
                    UnlockNyan(current)
                else
                    Notify(probe.code = 0 ? "Nyan is already running." : "Could not confirm FileVault. Check Nyan's SSH connection.")
            }
            return
        }
        pid := WinGetPID(hwnd)
        isOpen := DialogCheck(hwnd, pid)
        connection := FindConnection(hwnd, pid)
        if !connection || !isOpen.Call()
            return
        credential := WinGetTitle(connection)
        if !ValidCredential(credential)
            return
        handledWindows[hwnd] := isOpen
        current := () => !exiting && isOpen.Call() && FindConnection(hwnd, pid) = connection
            && WinGetTitle(connection) == credential
        Autofill(hwnd, credential, current)
    } catch TargetError {
        ; Jump closed the dialog or its owner.
    } catch {
        if !exiting && (!IsSet(isOpen) || isOpen.Call())
            Notify("Autofill stopped. Check SSH and reopen the credentials dialog to retry.")
    } finally {
        busy := false
        if exiting
            ExitApp()
    }
}

ValidCredential(title) => RegExMatch(title, "^[\w.\\+-]+@[\w.-]+\z")

FindConnection(hwnd, pid) {
    owner := DllCall("GetWindow", "ptr", hwnd, "uint", 4, "ptr") ; GW_OWNER
    candidate := 0
    for w in WinGetList("ahk_exe JumpClient.exe ahk_pid " pid) {
        if !InStr(WinGetTitle(w), "@")
            continue
        if w = owner
            return w
        candidate := candidate ? -1 : w
    }
    return !owner && candidate > 0 ? candidate : 0
}

Autofill(hwnd, credential, current) {
    if !EnsureKeys(current)
        return
    host := lan
    result := Connect(host, current, credential)
    if Unreachable(result) {
        host := "nyan"
        result := Connect(host, current, credential)
    } else if Preboot(result) {
        if !UnlockNyan(current) || !WaitForBoot(current)
            return
        result := Connect(host, current, credential)
    }
    if result.code = 3 && current.Call() {
        if !Ask("Bitwarden is locked on Nyan. Open an SSH terminal to unlock it?", current)
            return
        if !Terminal(ssh ' -a -t ' host ' "PATH=/opt/homebrew/bin:$PATH ~/bin/bw-session.sh"', current)
            return
        result := Connect(host, current, credential)
    }
    if !current.Call()
        return
    switch result.code {
        case 0:
            password := DecodePassword(result.out)
            result := ""
            try FillCredentials(hwnd, &password, current)
            finally password := ""
        case 3: Notify("Bitwarden is still locked on Nyan. Reopen the dialog to retry.")
        case 4: Notify("No matching Bitwarden login. Check the connection name and reopen the dialog.")
        default: Notify("Couldn't retrieve the password from Nyan. Check SSH and Bitwarden.")
    }
}

FillCredentials(hwnd, &password, current) {
    ; Text mode maps these to navigation keys, not literal characters.
    if RegExMatch(password, "[\x08\x09\x0a\x0d]") {
        Notify("This password contains control characters. Enter it manually.")
        return
    }
    if !current.Call()
        return
    WinActivate(hwnd)
    if !WinWaitActive(hwnd, , 2)
        return
    Sleep(200)
    if !current.Call() || !WinActive(hwnd)
        return
    SendInput("{Text}" password)
    password := ""
    Sleep(100)
    if current.Call() && WinActive(hwnd)
        SendInput("{Enter}")
}

; The command is constant. Only stdin carries window data. jq emits one
; base64 record so whitespace and embedded line endings survive transport.
LookupCommand() {
    static script := "
    (
    export PATH=/opt/homebrew/bin:$PATH
    IFS= read -r cred || exit 5
    [ -f ~/.bw_session ] || exit 3
    export BW_SESSION=$(cat ~/.bw_session)
    [ "$(bw status --nointeraction | jq -r .status)" = unlocked ] || exit 3
    set -o pipefail
    lookup() {
        for query in "$cred" "${cred#*@}"; do
            hit=$(bw list items --nointeraction --search "$query" | jq -r --arg c "$cred" '
                first(.[] | select(.type == 1 and (.name == $c or .login.username == $c))
                    | .login.password | strings | select(length > 0) | @base64) // empty') || exit 5
            if [ -n "$hit" ]; then
                printf '%s\n' "$hit"
                exit 0
            fi
        done
    }
    lookup
    bw sync --nointeraction >/dev/null || exit 5
    lookup
    exit 4
    )"
    return '"' StrReplace(script, '"', '\"') '"'
}

Connect(host, current, credential := "", timeout := 300000) {
    cmd := ssh " -a -T -v -o BatchMode=yes -o PreferredAuthentications=publickey -o ConnectTimeout=5 " host
    return Hidden(cmd " " (credential = "" ? "true" : LookupCommand()), current,
        credential = "" ? "" : credential "`n", timeout)
}

Unreachable(r) => r.code = 255 && RegExMatch(r.err,
    "im)^ssh: connect to host 192\.168\.0\.42 port 22: (Connection (timed out|refused)|No route to host|Network is unreachable|Host is down)\s*$")

Preboot(r) {
    if r.code != 255
        return false
    ; Some macOS versions still advertise publickey behind the lock banner.
    if RegExMatch(r.err, "i)This system is locked\.\s+To unlock it, use a local\s+account name and password")
        return true
    return !RegExMatch(r.err, "i)(Authentications that can continue:|Permission denied \()[^\r\n]*publickey")
        && RegExMatch(r.err, "im)(Authentications that can continue: |Permission denied \()(keyboard-interactive|password)(,(keyboard-interactive|password))*\)?\.?\r?$")
}

DecodePassword(out) {
    text := RTrim(out, "`r`n")
    if !RegExMatch(text, "^[A-Za-z0-9+/]+={0,2}\z") || Mod(StrLen(text), 4)
        throw Error("Invalid password record")
    bytes := Buffer(StrLen(text) // 4 * 3)
    if !DllCall("Crypt32\CryptStringToBinaryW", "str", text, "uint", 0, "uint", 1, "ptr", bytes,
        "uint*", &size := bytes.Size, "ptr", 0, "ptr", 0) || !size
        throw Error("Invalid password encoding")
    if DllCall("msvcrt\memchr", "ptr", bytes, "int", 0, "uptr", size, "ptr")
        throw Error("Password contains a null byte")
    return StrGet(bytes, size, "UTF-8")
}

AgentStatus(current) => Hidden(A_WinDir "\System32\OpenSSH\ssh-add.exe -l", current).code

EnsureKeys(current) {
    status := AgentStatus(current)
    if status = 0
        return true
    if status != 1 && status != 2
        throw Error("SSH agent unavailable")
    return Ask("No SSH keys are available. Open a terminal to load them?", current) && LoadKeys(current)
}

LoadKeys(current) {
    ; The UTF-8 loader does not parse under Windows PowerShell 5.1.
    cmd := '"C:\Program Files\PowerShell\7\pwsh.exe" -NoProfile -ExecutionPolicy Bypass -File "C:\Users\m\bin\load-ssh-keys.ps1"'
    if !Terminal(cmd, current)
        return false
    if AgentStatus(current) = 0
        return true
    Notify("No keys loaded. Use Load SSH Keys to try again.")
    return false
}

Terminal(cmd, current) {
    if !current.Call()
        return false
    Run(cmd, , , &pid)
    ; This terminal belongs to the user, not the cancellable job.
    while current.Call() {
        if !ProcessExist(pid)
            return current.Call()
        Sleep(100)
    }
    return false
}

Notify(message) => TrayTip(message, "Jump Desktop autofill")

Ask(message, current) => PromptUser(message, current, false) = "Yes"

PromptUser(message, current, secret) {
    if !current.Call()
        return ""
    title := "Jump Desktop autofill"
    watch := CloseStalePrompt.Bind(current, title " ahk_pid " ProcessExist())
    SetTimer(watch, 100)
    try {
        if !secret
            return MsgBox(message, title, "YesNoCancel Icon? Default2")
        box := InputBox(message, title, "Password w390 h145")
        return box.Result = "OK" ? box.Value : ""
    } finally {
        SetTimer(watch, 0)
    }
}

CloseStalePrompt(current, selector) {
    try {
        if current.Call()
            return
    }
    if hwnd := WinExist(selector)
        WinClose(hwnd)
}

UnlockNyan(current) {
    pw := LocalPassword(current)
    if pw = "" || !current.Call()
        return false
    dir := PrivateDirectory()
    try {
        path := dir "\askpass.cmd"
        FileAppend('@echo off`r`n"C:\Program Files\PowerShell\7\pwsh.exe" -NoProfile -NonInteractive -Command "[Console]::Out.Write($env:_NYAN_UNLOCK_PW)"`r`n', path, "UTF-8-RAW")
        result := Hidden(ssh " -a -o PreferredAuthentications=keyboard-interactive,password -o PubkeyAuthentication=no"
            " -o IdentityAgent=none -o NumberOfPasswordPrompts=1 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 " lan,
            current, "", 30000, Map("SSH_ASKPASS", path, "SSH_ASKPASS_REQUIRE", "force", "_NYAN_UNLOCK_PW", pw))
    } finally {
        pw := ""
        DirDelete(dir, true)
    }
    if !result.code || InStr(result.out result.err, "successfully unlocked")
        Notify("FileVault unlock sent to Nyan.")
    else if RegExMatch(result.err, "i)(connection .*closed|closed by remote host)")
        Notify("Nyan disconnected before confirming the FileVault unlock.")
    else {
        Notify("Could not send the FileVault unlock. Check Nyan and try again.")
        return false
    }
    return true
}

LocalPassword(current) {
    static bw := "C:\ProgramData\chocolatey\bin\bw.exe "
    loop 3 {
        master := PromptUser((A_Index = 1 ? "Nyan is waiting for FileVault." : "Unlock failed. Attempt " A_Index " of 3.")
            "`nEnter your Bitwarden master password on this PC:", current, true)
        if master = "" || !current.Call()
            return ""
        key := ""
        try {
            unlock := Hidden(bw "unlock --raw", current, master "`n")
            master := ""
            key := Trim(unlock.out, " `t`r`n")
            if unlock.code || key = ""
                continue
            unlock := ""
            login := Hidden(bw "get password nyan@nyan --raw --nointeraction", current, "", 300000, Map("BW_SESSION", key))
            if login.code || login.out = ""
                throw Error("FileVault login unavailable")
            return RTrim(login.out, "`r`n")
        } finally {
            master := unlock := ""
            try {
                if Hidden(bw "lock --nointeraction", 0, "", 15000, Map("BW_SESSION", key)).code
                    throw Error("Could not lock Bitwarden")
            } catch {
                Notify("Couldn't confirm the local lock. Run bw lock on this PC.")
                throw
            } finally {
                key := ""
                EnvSet("BW_SESSION", "")
            }
        }
    }
    Notify("Bitwarden unlock failed three times. Try again from the tray menu.")
    return ""
}

WaitForBoot(current) {
    deadline := NowMs() + 90000
    while current.Call() && NowMs() < deadline {
        Sleep(100)
        if NowMs() >= deadline
            break
        if Connect(lan, current, "", deadline - NowMs()).code = 0
            return true
        loop 20 {
            if !current.Call() || NowMs() >= deadline
                return false
            Sleep(100)
        }
    }
    return false
}

; --- helpers ---

NowMs() => DllCall("GetTickCount64", "uint64")

PrivateDirectory() {
    guid := Buffer(16)
    name := Buffer(78)
    if DllCall("ole32\CoCreateGuid", "ptr", guid) || !DllCall("ole32\StringFromGUID2", "ptr", guid, "ptr", name, "int", 39)
        throw Error("Cannot allocate askpass directory")
    path := A_Temp "\jump-" StrGet(name)
    ; Protected DACL, owner rights only, inherited by the command file.
    if !DllCall("advapi32\ConvertStringSecurityDescriptorToSecurityDescriptorW", "str", "D:P(A;OICI;FA;;;OW)",
        "uint", 1, "ptr*", &sd := 0, "ptr", 0)
        throw OSError()
    try {
        sa := Buffer(3 * A_PtrSize, 0)
        NumPut("uint", sa.Size, sa)
        NumPut("ptr", sd, sa, A_PtrSize)
        if !DllCall("CreateDirectoryW", "str", path, "ptr", sa)
            throw OSError()
        return path
    } finally {
        DllCall("LocalFree", "ptr", sd)
    }
}

class Pipe {
    read := 0
    write := 0
    size := 0

    __New(input := false) {
        if !DllCall("CreatePipe", "ptr*", &r := 0, "ptr*", &w := 0, "ptr", 0, "uint", 65536)
            throw OSError()
        this.read := r
        this.write := w
        if !DllCall("SetHandleInformation", "ptr", input ? r : w, "uint", 1, "uint", 1)
            throw OSError()
        if !input
            this.data := Buffer(4096)
    }

    CloseWrite() {
        DllCall("CloseHandle", "ptr", this.write)
        this.write := 0
    }

    __Delete() {
        if this.write
            this.CloseWrite()
        if this.read
            DllCall("CloseHandle", "ptr", this.read)
    }

    Send(text) {
        if text != "" {
            buf := Buffer(StrPut(text, "UTF-8"))
            StrPut(text, buf, "UTF-8")
            if buf.Size > 65536 || !DllCall("WriteFile", "ptr", this.write, "ptr", buf, "uint", buf.Size - 1,
                "uint*", &n := 0, "ptr", 0) || n != buf.Size - 1
                throw Error("Cannot write helper input")
        }
        this.CloseWrite()
    }

    Drain() {
        if !DllCall("PeekNamedPipe", "ptr", this.read, "ptr", 0, "uint", 0, "ptr", 0, "uint*", &available := 0, "ptr", 0) {
            if A_LastError = 109 ; ERROR_BROKEN_PIPE
                return 0
            throw OSError()
        }
        if !available
            return 0
        if this.size + available > this.data.Size
            this.data.Size := Max(this.data.Size * 2, this.size + available)
        if !DllCall("ReadFile", "ptr", this.read, "ptr", this.data.Ptr + this.size, "uint", available,
            "uint*", &n := 0, "ptr", 0)
            throw OSError()
        this.size += n
        return n
    }

    Text() => this.size ? StrGet(this.data, this.size, "UTF-8") : ""
}

Hidden(cmd, current, input := "", timeout := 300000, env := 0) {
    if current && !current.Call()
        throw Error("Request cancelled")
    job := process := thread := 0
    try {
        job := DllCall("CreateJobObjectW", "ptr", 0, "ptr", 0, "ptr")
        limits := Buffer(A_PtrSize = 8 ? 144 : 112, 0)
        NumPut("uint", 0x2000, limits, 16) ; JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if !job || !DllCall("SetInformationJobObject", "ptr", job, "int", 9, "ptr", limits, "uint", limits.Size)
            throw OSError()
        stdin := Pipe(true), stdout := Pipe(), stderr := Pipe()
        si := Buffer(A_PtrSize = 8 ? 104 : 68, 0)
        NumPut("uint", si.Size, si)
        NumPut("uint", 0x100, si, A_PtrSize = 8 ? 60 : 44)
        NumPut("ptr", stdin.read, "ptr", stdout.write, "ptr", stderr.write, si, si.Size - 3 * A_PtrSize)
        pi := Buffer(2 * A_PtrSize + 8, 0)
        ; CREATE_NO_WINDOW | CREATE_SUSPENDED: assign before any child can spawn.
        try {
            if env {
                for name, value in env
                    EnvSet(name, value)
            }
            if !DllCall("CreateProcessW", "ptr", 0, "str", cmd, "ptr", 0, "ptr", 0, "int", true,
                "uint", 0x08000004, "ptr", 0, "ptr", 0, "ptr", si, "ptr", pi)
                throw OSError()
            process := NumGet(pi, 0, "ptr")
            thread := NumGet(pi, A_PtrSize, "ptr")
        } finally {
            if env {
                for name in env
                    EnvSet(name)
                env := value := ""
            }
        }
        if !DllCall("AssignProcessToJobObject", "ptr", job, "ptr", process) {
            DllCall("TerminateProcess", "ptr", process, "uint", 1)
            throw Error("Cannot supervise helper")
        }
        stdout.CloseWrite()
        stderr.CloseWrite()
        if DllCall("ResumeThread", "ptr", thread, "int") = -1
            throw OSError()
        stdin.Send(input)
        input := ""
        start := NowMs()
        loop {
            if current && !current.Call()
                throw Error("Request cancelled")
            if NowMs() - start >= timeout
                throw Error("Helper timed out")
            done := DllCall("WaitForSingleObject", "ptr", process, "uint", 0) = 0
            if stdout.Drain() + stderr.Drain()
                continue
            if done
                break
            Sleep(75)
        }
        if !DllCall("GetExitCodeProcess", "ptr", process, "uint*", &code := 0)
            throw OSError()
        return {code: code, out: stdout.Text(), err: stderr.Text()}
    } finally {
        for handle in [job, thread, process] {
            if handle
                DllCall("CloseHandle", "ptr", handle)
        }
    }
}
