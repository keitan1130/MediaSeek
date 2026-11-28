#Requires AutoHotkey v2.0
#SingleInstance Force

; User settings: seconds and milliseconds.
MediaSeekSettings := {
    Hotkeys: Map(
        "^!+F7", -10,
        "^!+F8", 10,
        "^!+F9", -1,
        "^!+F10", 1
    ),
    SwitchSessionKey: "^!+F11",
    SendIntervalMs: 100,
    TimeoutMs: 1500,
    ShowPosition: true,
    PositionDisplayMs: 1000
}

if A_LineFile = A_ScriptFullPath {
    seeker := MediaSeeker(MediaSeekSettings, MediaApi(MediaSeekSettings.TimeoutMs))
    for key, seconds in MediaSeekSettings.Hotkeys {
        if !IsNumber(seconds) || !seconds
            throw ValueError("Hotkey " key " must have a nonzero number of seconds")
        Hotkey(key, ObjBindMethod(seeker, "Enqueue", seconds))
    }
    Hotkey(MediaSeekSettings.SwitchSessionKey, ObjBindMethod(seeker, "Enqueue", MediaSeeker.SwitchSessionCommand))
}

class MediaTiming {
    static PositionEstimateMs := 1000
    static TicksPerMs := 10000
}

class MediaSeeker {
    static SwitchSessionCommand := "switch-session"

    __New(settings, api) {
        for name in ["SendIntervalMs", "TimeoutMs", "PositionDisplayMs"] {
            milliseconds := settings.%name%
            if !IsInteger(milliseconds) || milliseconds < 1
                throw ValueError(name " must be a positive integer in milliseconds")
        }
        if settings.PositionDisplayMs > 0xFFFFFFFF
            throw ValueError("PositionDisplayMs exceeds the maximum timer period")
        this.Settings := settings
        this.Api := api
        this.PositionDisplay := settings.ShowPosition ? MediaPositionDisplay(settings.PositionDisplayMs) : 0
        this.Pending := []
        this.Session := 0
        this.SelectedSession := 0
        this.Operation := 0
        this.CancelDeadline := 0
        this.BlockedSeeks := Map()
        this.LastSeek := 0
        this.LastSentAt := -settings.SendIntervalMs
        this.Running := false
        this.Busy := false
        this.Timer := ObjBindMethod(this, "Tick")
    }

    Enqueue(command, *) {
        ; Only queue manipulation is critical; no COM calls or waits here.
        previousCritical := Critical()
        this.Pending.Push(command)
        if !this.Running {
            if this.PositionDisplay
                this.PositionDisplay.CaptureMonitor()
            this.Running := true
            SetTimer(this.Timer, 15)
        }
        Critical(previousCritical)
    }

    Tick() {
        if this.Busy
            return
        this.Busy := true
        try this.Update(MediaNowMs())
        finally {
            ; Do not race an Enqueue while stopping the timer.
            previousCritical := Critical()
            this.Busy := false
            if !this.Pending.Length && !this.Operation {
                this.Session := 0
                SetTimer(this.Timer, 0)
                this.Running := false
            }
            Critical(previousCritical)
        }
    }

    Update(now) {
        if !this.FinishSeek(now) || !this.Pending.Length
            return
        if this.Pending[1] = MediaSeeker.SwitchSessionCommand {
            this.Pending.RemoveAt(1)
            this.SelectNextSession(now)
            return
        }

        readStarted := MediaNowMs()
        try {
            if !this.Session {
                this.ReleaseFinishedSeeks()
                this.Session := this.SelectedSession ? this.SelectedSession : this.Api.CurrentSession()
                if this.Session && this.BlockedSeeks.Has(this.Session.Key) {
                    this.DropBatch()
                    return
                }
            }
            if this.Session && now - this.LastSentAt < this.Settings.SendIntervalMs
                return
            snapshot := this.Session ? this.Api.ReadSnapshot(this.Session, this.Settings.ShowPosition) : 0
        } catch {
            this.Api.Reset()
            snapshot := 0
        }
        now += MediaNowMs() - readStarted
        if !snapshot {
            if this.Session && this.SelectedSession && this.Session.Key = this.SelectedSession.Key
                this.SelectedSession := 0
            this.DropBatch()
            return
        }

        ; Session acquisition can yield while the manager is initializing.
        inputs := this.TakeSeeks()
        lastSeek := this.LastSeek && this.LastSeek.Session.Key = this.Session.Key ? this.LastSeek : 0
        plan := MediaPlanSeek(snapshot, inputs, lastSeek, now)
        if plan.ShouldSend {
            this.LastSentAt := now
            try this.Operation := this.Api.BeginSeek(this.Session, plan.Target)
            catch {
                this.ClearLastSeek()
                return
            }
            this.LastSeek := {Session: this.Session, Timeline: snapshot,
                Target: plan.Target, Position: plan.Target, At: 0, ValidUntil: 0}
        } else if plan.UseLastSeek {
            ; Re-anchor the estimate at the latest observed playback rate.
            lastSeek.Timeline := snapshot
            lastSeek.Position := plan.Position
            lastSeek.At := now
        } else
            this.LastSeek := 0

        if this.PositionDisplay
            this.ShowPosition(plan.Target, snapshot.EndTime)
    }

    TakeSeeks() {
        previousCritical := Critical()
        inputs := []
        ; A switch separates the seeks for the old and new session.
        for command in this.Pending {
            if command = MediaSeeker.SwitchSessionCommand
                break
            inputs.Push(command)
        }
        if inputs.Length
            this.Pending.RemoveAt(1, inputs.Length)
        Critical(previousCritical)
        return inputs
    }

    SelectNextSession(now) {
        try sessions := this.Api.GetSessions()
        catch {
            this.Api.Reset()
            return
        }
        if !sessions.Length
            return
        this.ReleaseFinishedSeeks()

        current := this.SelectedSession ? this.SelectedSession : this.Session
        if !current
            try current := this.Api.CurrentSession()
        currentIndex := 0
        if current {
            for index, session in sessions {
                if session.Key = current.Key {
                    currentIndex := index
                    break
                }
            }
        }

        Loop sessions.Length {
            candidate := sessions[Mod(currentIndex + A_Index - 1, sessions.Length) + 1]
            if this.BlockedSeeks.Has(candidate.Key)
                continue
            snapshot := 0
            try snapshot := this.Api.ReadSnapshot(candidate, this.Settings.ShowPosition)
            if !snapshot
                continue

            this.SelectedSession := candidate
            this.Session := candidate
            if this.LastSeek && this.LastSeek.Session.Key != candidate.Key
                this.ClearLastSeek()
            if this.PositionDisplay {
                plan := MediaPlanSeek(snapshot, [], 0, now)
                this.ShowPosition(plan.Target, snapshot.EndTime)
            }
            return
        }
    }

    FinishSeek(now) {
        if !this.Operation
            return true
        pending := true
        statusKnown := false
        try {
            pending := this.Api.IsPending(this.Operation)
            statusKnown := true
        }
        if this.CancelDeadline && now >= this.CancelDeadline {
            if pending {
                ; Keep the session reference alive so its identity cannot be reused.
                this.BlockedSeeks[this.Session.Key] := {Session: this.Session, Operation: this.Operation}
            }
            this.Operation := 0
            this.CancelDeadline := 0
            this.DropBatch()
            return false
        }

        if !pending {
            succeeded := false
            if !this.CancelDeadline
                try succeeded := this.Api.SeekResult(this.Operation)
            this.Operation := 0
            this.CancelDeadline := 0
            if succeeded {
                this.LastSeek.At := now
                this.LastSeek.ValidUntil := now + MediaTiming.PositionEstimateMs
            } else
                this.ClearLastSeek()
            return true
        }

        if !this.CancelDeadline {
            if statusKnown && now - this.LastSentAt < this.Settings.TimeoutMs
                return false
            this.CancelDeadline := now + this.Settings.TimeoutMs
            this.ClearLastSeek()
            try this.Api.Cancel(this.Operation)
        }
        return false
    }

    ReleaseFinishedSeeks() {
        finished := []
        for key, blocked in this.BlockedSeeks {
            pending := true
            try pending := this.Api.IsPending(blocked.Operation)
            if !pending
                finished.Push(key)
        }
        for key in finished
            this.BlockedSeeks.Delete(key)
    }

    DropBatch() {
        this.TakeSeeks()
        this.Session := 0
        this.ClearLastSeek()
    }

    ShowPosition(target, endTime) {
        if !this.Session.HasOwnProp("App") {
            app := "Media"
            try app := this.Api.SourceApp(this.Session)
            SplitPath(app, , , &extension, &name)
            this.Session.App := extension = "exe" ? StrUpper(SubStr(name, 1, 1)) SubStr(name, 2) : app
        }
        this.PositionDisplay.Show(this.Session.App, target, endTime)
    }

    ClearLastSeek() {
        this.LastSeek := 0
        if this.PositionDisplay
            this.PositionDisplay.Hide()
    }
}

MediaPlanSeek(snapshot, inputs, lastSeek, now) {
    ; A player can still report the position from before the last successful seek.
    useLastSeek := lastSeek && now < lastSeek.ValidUntil
        && lastSeek.Timeline.Updated = snapshot.Updated && lastSeek.Timeline.Position = snapshot.Position
        && lastSeek.Timeline.Minimum = snapshot.Minimum && lastSeek.Timeline.Maximum = snapshot.Maximum
    position := useLastSeek
        ? lastSeek.Position + (now - lastSeek.At) * MediaTiming.TicksPerMs * lastSeek.Timeline.Rate
        : snapshot.Position + snapshot.ElapsedTicks * snapshot.Rate
    position := MediaClamp(position, snapshot.Minimum, snapshot.Maximum)
    target := MediaTarget(position, inputs, snapshot.Minimum, snapshot.Maximum)
    duplicateBoundary := useLastSeek && target = lastSeek.Target
        && (target = snapshot.Minimum || target = snapshot.Maximum)
    return {Position: position, Target: target, UseLastSeek: useLastSeek,
        ShouldSend: target != Round(position) && !duplicateBoundary}
}

MediaNowMs() => DllCall("GetTickCount64", "int64")

MediaTimelineElapsed(updated, utcNow) {
    if updated <= 0
        return 0
    return Min(Max(0, utcNow - updated), MediaTiming.PositionEstimateMs * MediaTiming.TicksPerMs)
}

MediaClamp(position, minimum, maximum) => Min(maximum, Max(minimum, position))

MediaTarget(position, inputs, minimum, maximum) {
    ; Clamp each input in order: at the end, +10 then -1 means end minus 1.
    for seconds in inputs
        position := MediaClamp(position + seconds * 10000000, minimum, maximum)
    return Round(position)
}

class MediaPositionDisplay {
    __New(duration) {
        this.Duration := duration
        this.Monitor := 0
        this.Window := 0
        this.TextWidth := 0
        this.HideTimer := ObjBindMethod(this, "Hide")
    }

    CaptureMonitor() {
        foreground := DllCall("GetForegroundWindow", "ptr")
        this.Monitor := DllCall("MonitorFromWindow", "ptr", foreground, "uint", 2, "ptr")
    }

    Show(app, target, endTime) {
        if !this.Window {
            ; WS_EX_NOACTIVATE and WS_EX_TRANSPARENT keep the display out of the way.
            this.Window := Gui("+AlwaysOnTop -Caption +ToolWindow +E0x08000020", "MediaSeek")
            WinSetTransparent(255, this.Window.Hwnd)
            this.Window.BackColor := "202124"
            this.Window.MarginX := 16
            this.Window.MarginY := 11
            this.Window.SetFont("s10 cBAC4D2", "Segoe UI")
            this.AppText := this.Window.AddText("w208 r1 0x4080")
            this.Window.SetFont("s19 cFFFFFF", "Consolas")
            this.TimeText := this.Window.AddText("xm y+3 w208 r1")
        }

        time := MediaFormatTime(target) " / " MediaFormatTime(endTime)
        width := Max(208, StrLen(time) * 15)
        if width != this.TextWidth {
            this.AppText.Move(, , width)
            this.TimeText.Move(, , width)
            this.TextWidth := width
        }
        this.AppText.Text := app
        this.TimeText.Text := time

        info := Buffer(40, 0)
        NumPut("uint", info.Size, info)
        if this.Monitor && DllCall("GetMonitorInfoW", "ptr", this.Monitor, "ptr", info, "int") {
            ; MONITORINFO places the working rectangle after the monitor rectangle.
            left := NumGet(info, 20, "int")
            top := NumGet(info, 24, "int")
            right := NumGet(info, 28, "int")
        } else
            MonitorGetWorkArea(, &left, &top, &right)

        scale := A_ScreenDPI / 96
        inset := Round(20 * scale)
        windowWidth := Round(width * scale) + 2 * Round(this.Window.MarginX * scale)
        x := Max(left, right - inset - windowWidth)
        this.Window.Show(Format("NA AutoSize x{} y{}", x, top + inset))
        SetTimer(this.HideTimer, -this.Duration)
    }

    Hide() {
        SetTimer(this.HideTimer, 0)
        if this.Window
            this.Window.Hide()
    }
}

MediaFormatTime(ticks) {
    seconds := Max(0, Floor(ticks / 10000000))
    return seconds >= 3600
        ? Format("{}:{:02}:{:02}", seconds // 3600, Mod(seconds // 60, 60), Mod(seconds, 60))
        : Format("{:02}:{:02}", seconds // 60, Mod(seconds, 60))
}

; ABI method slots are grouped by their owning interface, not by numeric value.
class MediaAbi {
    static Manager := {GetCurrentSession: 6, GetSessions: 7}
    static ManagerStatics := {RequestAsync: 6}
    static VectorView := {GetAt: 6, Size: 7}
    static Session := {SourceAppUserModelId: 6, GetTimelineProperties: 8,
        GetPlaybackInfo: 9, TryChangePlaybackPositionAsync: 24}
    static Playback := {Controls: 6, Status: 7, Rate: 10}
    static Controls := {IsPlaybackPositionEnabled: 20}
    static Timeline := {StartTime: 6, EndTime: 7, MinSeekTime: 8,
        MaxSeekTime: 9, Position: 10, LastUpdatedTime: 11}
    static Reference := {Value: 6}
    static AsyncInfo := {Status: 7, Cancel: 9}
    static AsyncOperation := {GetResults: 8}
    static Playing := 4
    static AsyncStatus := {Started: 0, Completed: 1, Canceled: 2, Error: 3}
}

class MediaApi {
    __New(timeoutMs) {
        this.TimeoutMs := timeoutMs
        this.Manager := 0
    }

    Reset() => this.Manager := 0

    SessionManager() {
        if !this.Manager
            this.Manager := MediaManager(this.TimeoutMs)
        return this.Manager
    }

    CurrentSession() {
        session := MediaGet(this.SessionManager(), MediaAbi.Manager.GetCurrentSession)
        return session ? this.DescribeSession(session) : 0
    }

    GetSessions() {
        view := MediaGet(this.SessionManager(), MediaAbi.Manager.GetSessions)
        sessions := []
        if !view
            return sessions
        count := MediaGet(view, MediaAbi.VectorView.Size, "uint")
        Loop count {
            try {
                ComCall(MediaAbi.VectorView.GetAt, view, "uint", A_Index - 1, "ptr*", &handle := 0)
                if handle
                    sessions.Push(this.DescribeSession(ComValue(13, handle, 1)))
            }
        }
        return sessions
    }

    DescribeSession(session) {
        identity := ComObjQuery(session, "{00000000-0000-0000-C000-000000000046}")
        return {Handle: session, Key: identity.Ptr}
    }

    ReadSnapshot(selectedSession, includeEndTime := false) {
        session := selectedSession.Handle
        playback := MediaGet(session, MediaAbi.Session.GetPlaybackInfo)
        controls := MediaGet(playback, MediaAbi.Playback.Controls)
        if !MediaGet(controls, MediaAbi.Controls.IsPlaybackPositionEnabled, "uchar")
            return 0
        timeline := MediaGet(session, MediaAbi.Session.GetTimelineProperties)
        minimum := Max(MediaGet(timeline, MediaAbi.Timeline.StartTime, "int64"),
            MediaGet(timeline, MediaAbi.Timeline.MinSeekTime, "int64"))
        maximum := MediaGet(timeline, MediaAbi.Timeline.MaxSeekTime, "int64")
        endTime := maximum
        if includeEndTime || maximum <= minimum
            try endTime := MediaGet(timeline, MediaAbi.Timeline.EndTime, "int64")
        if maximum <= minimum
            maximum := endTime
        if maximum <= minimum
            return 0
        position := MediaGet(timeline, MediaAbi.Timeline.Position, "int64")
        updated := MediaGet(timeline, MediaAbi.Timeline.LastUpdatedTime, "int64")
        rate := 0.0
        elapsedTicks := 0
        if MediaGet(playback, MediaAbi.Playback.Status, "int") = MediaAbi.Playing {
            rate := 1.0
            if reference := MediaGet(playback, MediaAbi.Playback.Rate)
                rate := MediaGet(reference, MediaAbi.Reference.Value, "double")
            DllCall("GetSystemTimeAsFileTime", "int64*", &utcNow := 0)
            elapsedTicks := MediaTimelineElapsed(updated, utcNow)
        }
        return {Position: position, Updated: updated, ElapsedTicks: elapsedTicks,
            Minimum: minimum, Maximum: maximum, EndTime: Max(maximum, endTime), Rate: rate}
    }

    SourceApp(session) {
        name := 0
        try {
            ComCall(MediaAbi.Session.SourceAppUserModelId, session.Handle, "ptr*", &name)
            buffer := DllCall("combase\WindowsGetStringRawBuffer", "ptr", name,
                "uint*", &length := 0, "ptr")
            return length ? StrGet(buffer, length, "UTF-16") : "Media"
        } finally {
            if name
                DllCall("combase\WindowsDeleteString", "ptr", name)
        }
    }

    BeginSeek(session, target) {
        ComCall(MediaAbi.Session.TryChangePlaybackPositionAsync, session.Handle,
            "int64", target, "ptr*", &operation := 0)
        return ComValue(13, operation, 1)
    }

    IsPending(operation) {
        status := MediaAsyncStatus(operation)
        switch status {
            case MediaAbi.AsyncStatus.Started:
                return true
            case MediaAbi.AsyncStatus.Completed, MediaAbi.AsyncStatus.Canceled, MediaAbi.AsyncStatus.Error:
                return false
            default:
                throw Error("Unknown media operation status: " status)
        }
    }

    SeekResult(operation) => MediaGet(operation, MediaAbi.AsyncOperation.GetResults, "uchar")
    Cancel(operation) => MediaCancel(operation)
}

MediaManager(timeoutMs) {
    static initialized := DllCall("combase\RoInitialize", "uint", 0, "int")
    name := "Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager"
    DllCall("combase\WindowsCreateString", "wstr", name, "uint", StrLen(name),
        "ptr*", &hstring := 0, "HRESULT")
    try {
        iid := Buffer(16)
        DllCall("ole32\CLSIDFromString", "wstr", "{2050C4EE-11A0-57DE-AED7-C97C70338245}",
            "ptr", iid, "HRESULT")
        DllCall("combase\RoGetActivationFactory", "ptr", hstring, "ptr", iid,
            "ptr*", &factory := 0, "HRESULT")
        factory := ComValue(13, factory, 1)
        ComCall(MediaAbi.ManagerStatics.RequestAsync, factory, "ptr*", &operation := 0)
        return MediaAwait(ComValue(13, operation, 1), timeoutMs)
    } finally {
        DllCall("combase\WindowsDeleteString", "ptr", hstring)
    }
}

; Read an ABI property, taking ownership of returned COM references.
MediaGet(object, index, type := "ptr") {
    ComCall(index, object, type "*", &value := 0)
    return type = "ptr" && value ? ComValue(13, value, 1) : value
}

MediaAsyncStatus(operation) {
    info := ComObjQuery(operation, "{00000036-0000-0000-C000-000000000046}")
    return MediaGet(info, MediaAbi.AsyncInfo.Status, "int")
}

MediaCancel(operation) {
    info := ComObjQuery(operation, "{00000036-0000-0000-C000-000000000046}")
    ComCall(MediaAbi.AsyncInfo.Cancel, info)
}

; Only initial manager acquisition waits; seek operations are polled by Tick.
MediaAwait(operation, timeoutMs) {
    started := MediaNowMs()
    while MediaAsyncStatus(operation) = MediaAbi.AsyncStatus.Started {
        if MediaNowMs() - started >= timeoutMs {
            try MediaCancel(operation)
            throw Error("Media manager initialization timed out")
        }
        Sleep(10)
    }
    return MediaGet(operation, MediaAbi.AsyncOperation.GetResults)
}
