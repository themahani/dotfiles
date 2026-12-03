pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.Pam

// Session lock state and the password check. Only a successful PAM
// authentication unlocks; there is deliberately no IPC call to unlock.
// Locking follows logind: loginctl lock-session (Super+Escape, hypridle's
// idle timeout) and every suspend, which waits until the lock is shown.
Singleton {
    id: root
    property bool locked: false
    property bool secure: false         // the compositor confirmed the lock covers every output
    property string sessionPath: ""     // this login session's logind object
    property string password: ""
    property bool checking: false
    property bool failed: false
    property int failures: 0            // bumps on each failure, for the shake
    property string message: ""         // PAM's own explanation, e.g. a faillock notice

    // Fingerprint runs as its own PAM session next to the password one.
    property bool fingerprintEnrolled: false
    property string fingerprint: "off"  // "off", "listening", "mismatch", "paused" or "exhausted"
    property string fingerprintPrompt: ""   // fprintd's own wording, naming the enrolled finger
    // Misses over the whole lock. pam_fprintd's max-tries counts per PAM
    // session, and a new session starts after every wake-up or error.
    property int fingerprintMisses: 0
    readonly property int fingerprintTries: 5
    property bool sleeping: false       // from logind's PrepareForSleep until the wake-up
    // Input on the lock screen within the last 30 seconds. The scan only runs
    // while someone is there, so a suspend rarely finds it open. Aborting it
    // on PrepareForSleep races fprintd suspending the reader, and when fprintd
    // loses, the reader drops off USB and fprintd hangs until it is killed.
    property bool present: false

    // A reload starts the config over with locked false, and the new
    // WlSessionLock then releases the session. Don't reload on file changes
    // while locked.
    Binding { target: Quickshell; property: "watchFiles"; value: !root.locked }

    onLockedChanged: updateSleepDelay()
    onSecureChanged: {
        updateSleepDelay();
        // Tell logind, so loginctl and other tools see the session as locked.
        if (sessionPath) Quickshell.execDetached(["gdbus", "call", "--system", "--dest", "org.freedesktop.login1",
            "--object-path", sessionPath, "--method", "org.freedesktop.login1.Session.SetLockedHint", String(secure)]);
    }
    Component.onCompleted: updateSleepDelay()

    function lock() {
        if (locked) return;
        Panels.close();
        password = "";
        failed = false;
        message = "";
        fingerprintMisses = 0;
        present = true;
        presence.restart();
        locked = true;
        enrolled.running = true;        // fingers may have been enrolled since the last lock
    }
    function unlock() {
        locked = false;
        password = "";
        if (pam.active) pam.abort();
        if (finger.active) finger.abort();
        fingerprint = "off";
        present = false;
        presence.stop();
    }
    // Hyprland gives the keyboard to a lock surface only when the pointer
    // moves over it. A suspend takes the outputs away, and the lock surfaces
    // made for them on wake-up get no keyboard until the mouse moves. Warping
    // the pointer to where it already is makes Hyprland give the keyboard to
    // the lock surface under it; every surface's field shares the password.
    function grabKeyboard() { if (locked) keyboard.restart(); }
    Timer {
        id: keyboard
        interval: 300
        onTriggered: if (root.locked) Hyprland.dispatch(
            "function() local p = hl.get_cursor_pos(); if p then hl.dispatch(hl.dsp.cursor.move({ x = p.x, y = p.y })) end end")
    }

    // Key presses and pointer motion on the lock screen.
    function activity() {
        if (!locked || sleeping) return;
        presence.restart();
        if (present) return;
        present = true;
        listenForFingerprint();
    }
    function listenForFingerprint() {
        if (!locked || sleeping || !fingerprintEnrolled || finger.active) return;
        if (fingerprintMisses >= fingerprintTries) { fingerprint = "exhausted"; return; }
        if (!present) { fingerprint = "paused"; return; }
        fingerprint = "listening";
        finger.start();
        if (!finger.active) fingerprint = "off";     // fprintd or the PAM file is missing
    }
    function submit() {
        if (!locked || checking || password === "") return;
        checking = true;
        failed = false;
        message = "";
        pam.start();
    }

    // lock/pam/password: the system-auth stack without fingerprint login.
    PamContext {
        id: pam
        configDirectory: Quickshell.shellPath("lock/pam")
        config: "password"
        onPamMessage: {
            if (responseRequired) respond(root.password);
            else if (messageIsError) root.message = message;
        }
        onCompleted: result => {
            root.checking = false;
            root.password = "";
            if (result === PamResult.Success) {
                root.failures = 0;
                root.unlock();
                return;
            }
            root.failed = true;
            root.failures++;
            if (result === PamResult.MaxTries) root.message = "Too many attempts. Try again later.";
        }
        onError: error => {
            root.checking = false;
            root.password = "";
            root.failed = true;
            root.failures++;
            root.message = "Authentication error: " + PamError.toString(error);
        }
    }

    PamContext {
        id: finger
        configDirectory: Quickshell.shellPath("lock/pam")
        config: "fingerprint"
        onPamMessage: {
            presence.restart();     // a finger on the reader counts as someone there
            if (responseRequired) respond("");
            else if (!messageIsError) root.fingerprintPrompt = message;
            else if (root.locked) {
                // Counts retry hints ("too fast") too, which errs toward the password.
                root.fingerprintMisses++;
                if (root.fingerprintMisses >= root.fingerprintTries) {
                    Qt.callLater(() => { if (finger.active) finger.abort(); });
                    root.fingerprint = "exhausted";
                    return;
                }
                root.fingerprint = "mismatch";
                backToListening.restart();
            }
        }
        onCompleted: result => {
            if (result === PamResult.Success && root.locked) { root.unlock(); return; }
            if (!root.locked) return;
            // Five mismatches end the session; anything else (the reader busy
            // elsewhere, fprintd restarting) is retried shortly.
            if (result === PamResult.Failed || result === PamResult.MaxTries) root.fingerprint = "exhausted";
            else retry.restart();
        }
        onError: { if (root.locked) retry.restart(); }
    }
    Timer {
        id: presence
        interval: 30000
        onTriggered: {
            root.present = false;
            retry.stop();
            backToListening.stop();
            if (finger.active) finger.abort();
            if (root.fingerprint === "listening" || root.fingerprint === "mismatch") root.fingerprint = "paused";
        }
    }
    Timer { id: backToListening; interval: 2000; onTriggered: if (root.fingerprint === "mismatch") root.fingerprint = "listening" }
    Timer { id: retry; interval: 5000; onTriggered: root.listenForFingerprint() }

    // Suspend waits for this delay inhibitor, held whenever the screen isn't
    // securely locked, and released once the lock is shown. If locking fails,
    // logind suspends anyway after InhibitDelayMaxSec. It holds the inhibitor
    // with cat on the shell's stdin pipe, so it ends when the shell does:
    // an inhibitor left behind by a crashed shell would delay every suspend.
    Process {
        id: sleepDelay
        command: ["systemd-inhibit", "--no-ask-password", "--what=sleep", "--mode=delay", "--who=Quickshell",
            "--why=Lock the screen before sleep", "cat"]
        stdinEnabled: true
        onExited: holdAgain.restart()     // taken again below if still needed
    }
    function updateSleepDelay() { sleepDelay.running = !(locked && secure); }
    Timer { id: holdAgain; interval: 2000; onTriggered: root.updateSleepDelay() }

    // The session's object path, to tell its Lock signal from other sessions'.
    // "auto" finds the display session even though the shell runs outside it.
    Process {
        running: true
        command: ["gdbus", "call", "--system", "--dest", "org.freedesktop.login1", "--object-path", "/org/freedesktop/login1",
            "--method", "org.freedesktop.login1.Manager.GetSession", "auto"]
        stdout: SplitParser { onRead: line => { const path = line.match(/'([^']+)'/); if (path) root.sessionPath = path[1]; } }
    }

    // logind's signals: Lock for this session locks, and PrepareForSleep locks
    // before a suspend. fprintd suspends the reader with the system and can't
    // while a scan is open, and a scan left open across a suspend never
    // reports again, so stop the scan for the suspend and start a new one
    // after the wake-up, once the reader is back. gdbus only writes when
    // logind signals, so it gets SIGTERM when the shell exits instead of
    // waiting for a write to fail.
    Process {
        running: true
        command: ["setpriv", "--pdeathsig", "TERM", "gdbus", "monitor", "--system", "--dest", "org.freedesktop.login1"]
        stdout: SplitParser {
            onRead: line => {
                if (root.sessionPath && line.startsWith(root.sessionPath + ": org.freedesktop.login1.Session.Lock ")) {
                    root.lock();
                    return;
                }
                const match = line.match(/^\/org\/freedesktop\/login1: org\.freedesktop\.login1\.Manager\.PrepareForSleep \((true|false),\)/);
                if (!match) return;
                root.sleeping = match[1] === "true";
                if (root.sleeping) {
                    root.lock();
                    if (finger.active) finger.abort();
                    retry.stop();
                    afterWake.stop();
                } else {
                    afterWake.restart();
                }
            }
        }
    }
    // Someone opened the lid or pressed a key, so treat the wake-up as input.
    Timer { id: afterWake; interval: 2000; onTriggered: { root.present = false; root.activity(); root.grabKeyboard(); } }

    // Whether this account has fingerprints enrolled on any reader.
    Process {
        id: enrolled
        running: true
        command: ["fprintd-list", Quickshell.env("USER") || ""]
        property bool found: false
        onStarted: found = false
        stdout: SplitParser { onRead: line => { if (/^\s*-\s*#\d+:/.test(line)) enrolled.found = true; } }
        onExited: {
            root.fingerprintEnrolled = found;
            root.listenForFingerprint();
        }
    }

    IpcHandler {
        target: "lock"
        function lock(): void { root.lock(); }
        function status(): string {
            return JSON.stringify({locked: root.locked, checking: root.checking, failures: root.failures,
                fingerprint: root.fingerprint, fingerprintEnrolled: root.fingerprintEnrolled, present: root.present});
        }
    }
}
