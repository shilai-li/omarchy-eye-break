import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// The bar face of the eye-break timer, and the one place the schedule is
// advanced.
//
// Left click opens the dashboard — asking "how long have I got?" is what a
// click on a countdown means — right click pauses, middle click takes the
// break now.
//
// A bar surface exists per monitor, so this file is instantiated once per
// screen. None of those instances owns the clock: the schedule is one
// timestamp in a state file that every instance derives from and any instance
// may write. Only the first live instance advances the cycle automatically,
// which is what keeps a two-monitor desktop from raising two break screens.
BarWidget {
  id: root
  moduleName: "shilai_li.eye-break"

  // ---- Settings, clamped in Model.js. A hand-edited shell.json should give
  //      a working plugin at the nearest sane value rather than a broken one.
  readonly property int intervalMinutes: Model.intervalMinutes(setting("intervalMinutes", 20))
  readonly property int breakSeconds: Model.breakSeconds(setting("breakSeconds", 20))
  readonly property bool pauseWhenIdle: Model.boolSetting(setting("pauseWhenIdle", true), true)
  readonly property int idleGraceSeconds: Model.idleGraceSeconds(setting("idleGraceSeconds", 300))
  readonly property bool resumeOnReboot: Model.boolSetting(setting("resumeOnReboot", true), true)
  readonly property bool pauseInFullscreen: Model.boolSetting(setting("pauseInFullscreen", false), false)
  readonly property bool strictMode: Model.boolSetting(setting("strictMode", false), false)
  readonly property bool soundOnBreakEnd: Model.boolSetting(setting("soundOnBreakEnd", false), false)
  readonly property bool pauseMedia: Model.boolSetting(setting("pauseMedia", false), false)
  readonly property int preNotifySeconds: Model.preNotifySeconds(setting("preNotifySeconds", 0))
  readonly property bool showCountdown: Model.boolSetting(setting("showCountdown", true), true)

  readonly property real intervalMs: intervalMinutes * 60000
  readonly property real breakMs: breakSeconds * 1000

  // ---- Shared state. `now` is only a repaint pulse; nothing counts down.
  readonly property string stateDir: Quickshell.env("HOME") + "/.local/state/omarchy/eye-break"
  readonly property string statePath: stateDir + "/state.json"
  readonly property string omarchyPath: Quickshell.env("OMARCHY_PATH")

  property var state: Model.defaultState(Date.now())
  property real now: Date.now()
  property real bootTimeMs: 0

  // Set when there was no file to read. The first tick seeds one, by which
  // point the bar has been injected and the writer election is honest.
  property bool stateSeedNeeded: false

  // Whether a read has ever succeeded. A later read failure is a transient
  // fault, not a first run, and must not be answered by throwing away the
  // history we already hold.
  property bool stateLoaded: false

  // Guards the heads-up notification to one per cycle, keyed by the cycle it
  // belongs to so a new cycle re-arms it without any extra bookkeeping.
  property real warnedForCycle: 0

  // The main notification went idle and then resumed during this pause.
  // A notification created later, after a bar rebuild, never sends that edge.
  property bool idleResumeSeen: false

  // The one-second probe has reported this seat idle since it was armed.
  // Quiet after that is input. Quiet in the second it was created is not:
  // a new notification starts not-idle even when the seat has been empty
  // for hours.
  property bool probeSawIdle: false
  property real probeArmedAt: 0

  readonly property real remainingMs: Model.remainingMs(state, intervalMs, now)
  readonly property string status: Model.statusOf(state, intervalMs, now)
  readonly property bool dimmed: status === "paused" || status === "idle"
  readonly property bool onBreak: status === "break"
  readonly property real breakRemainingMs: Math.max(0, breakMs - (now - state.breakStartedAt))

  // One glyph for every state. The bar dims it while the timer is off and
  // colors it while a break is up; the words for the state are in the tooltip.
  readonly property string glyphText: "󰈈"
  // The clock, frozen while paused, and the break's own while one is up.
  readonly property string labelText: Model.barLabel(onBreak ? breakRemainingMs : remainingMs, showCountdown)
  readonly property string displayText: labelText === "" ? glyphText : glyphText + " " + labelText

  // Vertical bars have room for stacked icon-sized lines and nothing else, so
  // the countdown splits at its colons rather than being squeezed onto one.
  readonly property var verticalLines: {
    var lines = [glyphText]
    if (labelText === "") return lines
    var parts = labelText.split(":")
    for (var i = 0; i < parts.length; i++) lines.push(parts[i])
    return lines
  }

  // The bar's own foreground, and its urgent color while a break is up: the
  // one state that captures the display. Dimming is the button's own, so it
  // reads the same as every other inactive widget on the bar.
  readonly property color baseForeground: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color glyphColor: root.onBreak
    ? (bar ? bar.urgent : Commons.Color.urgent)
    : root.baseForeground

  // ---- Writer election. Every instance renders; the first one in the bar's
  //      own slot order advances the cycle. The order is the same array for
  //      all of them, so the choice needs no coordination.
  function amWriter() {
    if (!bar || typeof bar.moduleWidgets !== "function") return true
    var peers = bar.moduleWidgets(moduleName)
    return peers.length === 0 || peers[0] === root
  }

  function commit(next) {
    if (!next) return
    root.state = next
    stateFile.setText(Model.serializeState(next))
  }

  function adopt(text) {
    root.state = Model.parseState(text, Date.now())
  }

  // ---- The scheduler. Runs once a second on the writing instance; every
  //      other instance falls out after refreshing `now`.
  function tick() {
    var prevNow = root.now
    var at = Date.now()
    root.now = at
    if (!root.amWriter()) return

    if (root.stateSeedNeeded) {
      root.stateSeedNeeded = false
      root.commit(Model.startCycle(root.state, root.now))
      return
    }

    // A cycle from before the current OS boot belongs to the previous session;
    // start fresh on login instead of firing a break right after reboot.
    if (Model.isFromPreviousBoot(root.state, root.bootTimeMs, root.resumeOnReboot)) {
      root.commit(Model.startCycle(root.state, root.now))
      return
    }

    // A large jump between 1-second ticks means the machine was suspended.
    // Time spent asleep is not screen time, so exclude it from the cycle.
    if (root.stateLoaded && !Model.isPaused(root.state) && !Model.isBreaking(root.state)
        && at - prevNow > Model.SUSPEND_GAP_MS) {
      root.commit(Model.excludeSuspend(root.state, at - prevNow - 1000, root.intervalMs, at))
      return
    }

    // A break overlay that never reported back — the shell was killed
    // mid-break, or the plugin reloaded under it. Without this the widget
    // would sit on "on break" forever and never schedule again.
    if (Model.isBreakAbandoned(root.state, root.breakMs, root.now)) {
      root.commit(Model.recordBreak(root.state, "skipped", root.now))
      return
    }
    // An idle pause is the one paused state the clock may leave on its own,
    // and not while a break overlay is up: endIdle would record that break.
    if (Model.isBreaking(root.state)) return
    if (Model.isPaused(root.state)) {
      root.reconcileIdle()
      return
    }

    // Woken from suspend, or the shell was down. Nobody was here to take the
    // break, and firing one at the moment a lid opens interrupts the wrong
    // moment — start the cycle over instead.
    if (Model.isStale(root.state, root.intervalMs, root.now)) {
      root.commit(Model.startCycle(root.state, root.now))
      return
    }

    if (Model.isDue(root.state, root.intervalMs, root.now)) root.requestBreak()
    else root.maybeWarn()
  }

  function maybeWarn() {
    if (root.preNotifySeconds <= 0) return
    if (root.warnedForCycle === root.state.cycleStartedAt) return
    if (root.remainingMs > root.preNotifySeconds * 1000) return
    root.warnedForCycle = root.state.cycleStartedAt

    var command = root.omarchyPath && root.omarchyPath.length > 0
      ? [root.omarchyPath + "/bin/omarchy-notification-send"]
      : ["omarchy", "notification", "send"]
    Quickshell.execDetached(command.concat([
      "-g", "󰈈",
      "Eye break",
      "Looking away in " + Model.formatDuration(root.remainingMs)
    ]))
  }

  // ---- Raising the break. The overlay is a separate plugin kind so it can be
  //      a real fullscreen layer-shell surface instead of a popup pinned to
  //      the bar; the shell routes summon there because this plugin declares
  //      an overlay kind alongside its bar widget.
  function requestBreak() {
    if (!root.pauseInFullscreen) {
      root.startBreak()
      return
    }
    // Only asked once a cycle, at the moment it matters, so there is no
    // hyprctl running on the timer.
    if (!fullscreenProbe.running) fullscreenProbe.running = true
  }

  function applyFullscreenProbe(raw) {
    var fullscreen = false
    try {
      fullscreen = Number(JSON.parse(String(raw || "{}")).fullscreen) > 0
    } catch (e) {
      // hyprctl missing, or no focused window at all. Nothing to avoid
      // interrupting, so take the break.
      fullscreen = false
    }

    if (!root.amWriter()) return
    if (Model.isBreaking(root.state) || Model.isPaused(root.state)) return
    if (fullscreen) root.commit(Model.postpone(root.state, 60000))
    else root.startBreak()
  }

  function startBreak() {
    var host = root.bar && root.bar.shell ? root.bar.shell : null
    if (!host || typeof host.summon !== "function") {
      // Nothing to raise the overlay with. Start the cycle over rather than
      // recording anything: no break was ever offered, so charging the user a
      // skip would be blaming them for the shell's problem.
      root.commit(Model.startCycle(root.state, Date.now()))
      return
    }

    root.commit(Model.beginBreak(root.state, Date.now()))
    var raised = host.summon(root.moduleName, JSON.stringify({
      seconds: root.breakSeconds,
      strict: root.strictMode,
      sound: root.soundOnBreakEnd,
      pauseMedia: root.pauseMedia,
      statePath: root.statePath
    })) === true

    // The plugin was disabled between the tick and the summon, or the overlay
    // failed to load — both of which happen transiently during a plugin
    // hot-reload. Settle the break so the countdown is not left frozen, but
    // record nothing: an overlay the user never saw is not a skip, and
    // charging it to their adherence would make a shell hiccup look like a
    // bad habit.
    if (!raised) root.commit(Model.startCycle(root.state, Date.now()))
  }

  // ---- Actions. Shared by the panel, the mouse and the IPC target. Any
  //      instance may run them: they all end in one atomic write that every
  //      other instance picks up from the file.
  function togglePause() { root.commit(Model.togglePause(root.state, Date.now())) }
  function pauseTimer() { root.commit(Model.pause(root.state, Date.now(), "manual")) }
  function resumeTimer() { root.commit(Model.resume(root.state, Date.now(), "manual")) }
  function skipCycle() { root.commit(Model.recordBreak(root.state, "skipped", Date.now())) }
  function resetHistory() { root.commit(Model.clearHistory(root.state)) }

  function breakNow() {
    root.now = Date.now()
    root.startBreak()
  }

  function restartCycle() { root.commit(Model.startCycle(root.state, Date.now())) }

  // Applied locally first so the panel redraws on the keystroke itself; the
  // shell.json write comes back through the bar as the same value.
  function persistSettings(values) {
    var entry = { id: root.moduleName }
    for (var existing in root.settings) if (existing !== "id") entry[existing] = root.settings[existing]
    for (var key in values) entry[key] = values[key]

    root.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, entry)
  }

  function setInterval(minutes) {
    var next = Model.intervalMinutes(minutes)
    if (next === root.intervalMinutes) return
    root.persistSettings({ intervalMinutes: next })
  }

  function setBreakLength(seconds) {
    var next = Model.breakSeconds(seconds)
    if (next === root.breakSeconds) return
    root.persistSettings({ breakSeconds: next })
  }

  function setFlag(key, value) {
    var values = ({})
    values[key] = value === true
    root.persistSettings(values)
  }

  function statusJson() {
    var at = Date.now()
    var left = Model.remainingMs(root.state, root.intervalMs, at)
    var stats = Model.statsFor(root.state.history, at, root.intervalMs)
    return JSON.stringify({
      status: Model.statusOf(root.state, root.intervalMs, at),
      // The work cycle keeps elapsing during a break — recordBreak is what
      // resets it — so this stays honest rather than freezing. A status line
      // that wants "time until I am back at work" reads the break field.
      remainingSeconds: Math.ceil(left / 1000),
      remainingText: Model.formatCountdown(left),
      breakRemainingSeconds: Model.isBreaking(root.state)
        ? Math.max(0, Math.ceil((root.breakMs - (at - root.state.breakStartedAt)) / 1000))
        : 0,
      progress: Math.round(Model.cycleProgress(root.state, root.intervalMs, at) * 1000) / 1000,
      intervalMinutes: root.intervalMinutes,
      breakSeconds: root.breakSeconds,
      paused: Model.isPaused(root.state),
      pausedBy: root.state.pausedBy,
      streak: stats.streak,
      today: {
        taken: stats.taken,
        skipped: stats.skipped,
        adherencePercent: stats.adherencePercent
      }
    })
  }

  // ---- Panel plumbing. Shape contract for shell.summon/hide/toggle routing:
  //      Bar.findPanelWidget requires open/close/opened on the bar-widget
  //      root, and the popout coordinator prefers closeForPopoutSwitch.
  readonly property bool opened: panelLoader.item ? panelLoader.item.opened === true : false
  readonly property bool popoutSwitchClosing: panelLoader.item ? panelLoader.item.popoutSwitchClosing === true : false

  function open() { if (panelLoader.item) panelLoader.item.open() }
  function close() { if (panelLoader.item) panelLoader.item.close() }
  function togglePanel() { if (panelLoader.item) panelLoader.item.toggle() }
  function closeForPopoutSwitch() { if (panelLoader.item) panelLoader.item.closeForPopoutSwitch() }

  function injectPanel() {
    var target = panelLoader.item
    if (!target) return
    if ("bar" in target) target.bar = root.bar
    if ("settings" in target) target.settings = root.settings
    if ("anchorItem" in target) target.anchorItem = button
    if ("hostWidget" in target) target.hostWidget = root
  }

  // The countdown fills more slot than it paints a mark for. Horizontally the
  // dot takes the label width; vertically it takes one line, the same mark
  // every icon widget gets rather than a rule running the whole stack.
  readonly property real openPanelIndicatorWidth: button.labelWidth
  readonly property real openPanelIndicatorHeight: Math.max(Style.space(10), Math.round(Style.bar.iconSlot * 0.55))

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onBarChanged: injectPanel()
  onSettingsChanged: injectPanel()

  // Turning idle pausing off while idle-paused would otherwise strand the
  // countdown with nothing left to resume it.
  onPauseWhenIdleChanged: {
    if (root.pauseWhenIdle) return
    if (!root.amWriter()) return
    if (root.state.pausedBy !== "idle") return
    root.commit(Model.resume(root.state, Date.now(), "idle"))
  }

  Component.onCompleted: ensureDirProc.running = true

  // Seconds precision because this is a countdown, not a clock. The cost is
  // one repaint per second per monitor; the alternative is a label that lies
  // for up to a minute at the exact moment it matters most.
  SystemClock {
    id: clock
    precision: SystemClock.Seconds
    onDateChanged: root.tick()
  }

  // The state directory is ours alone, so creating it is a one-shot at
  // startup rather than something every write has to check. Reading btime here
  // guarantees bootTimeMs is known before stateFile loads.
  Process {
    id: ensureDirProc
    command: ["bash", "-c", "mkdir -p \"$1\" && awk '/^btime /{print $2}' /proc/stat", "_", root.stateDir]
    stdout: StdioCollector { id: bootTimeOut; waitForEnd: true }
    onExited: {
      var sec = Number(String(bootTimeOut.text || "").trim())
      if (isFinite(sec) && sec > 0) root.bootTimeMs = sec * 1000
      Qt.callLater(function() { stateFile.reload() })
    }
  }

  FileView {
    id: stateFile
    path: root.statePath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: {
      root.stateLoaded = true
      root.adopt(stateFile.text())
    }
    onFileChanged: stateFile.reload()
    onLoadFailed: {
      // Already holding a good state: this is a transient fault (a write in
      // flight, a directory that vanished). Keep what we have — the watch
      // will bring the next good read.
      if (root.stateLoaded) return
      // First run. Start a cycle from now and let the first tick seed the
      // file, by which point the writer is known.
      root.state = Model.defaultState(Date.now())
      root.stateSeedNeeded = true
    }
  }

  // ext-idle-notify only delivers edges, and a new notification does not
  // repeat an idle the previous one already sent. Rebuilding the bar therefore
  // leaves `pausedBy: "idle"` on disk with a monitor that will never say
  // "resumed" for that episode. The resumed edge is also the wrong signal on
  // its own: the screensaver launch is activity, after which Hyprland keeps
  // the notification not-idle for its whole timeout, not for a few dozen
  // milliseconds. The shell remembers that launch and leaves the away-cycle
  // armed; a lock screen stays locked when the screensaver fails to appear.
  // Those two are what "still away" means. The one-second probe only covers
  // the gap where this notification was created while the seat was already
  // empty and the shell has not armed a cycle yet.
  function reconcileIdle() {
    if (!root.amWriter()) return
    if (root.state.pausedBy !== "idle" || Model.isBreaking(root.state)) return
    if (idleMonitor.isIdle || presenceProbe.isIdle) return

    var quiet = root.probeArmedAt > 0 ? root.now - root.probeArmedAt : 0
    // Ask the shell only once the seat-side reading could possibly be a
    // return. A "no" from the shell is re-checked on the next tick; spawning
    // the probe while the one-second notification still says idle cannot
    // change the answer.
    if (!Model.idlePauseShouldClear({
      monitorIdle: false,
      probeIdle: false,
      shellKnown: true,
      shellInCycle: false,
      sessionLocked: false,
      resumeSeen: root.idleResumeSeen,
      probeSawIdle: root.probeSawIdle,
      probeQuietMs: quiet
    })) return
    if (idleWitnessProc.running) return
    idleWitnessProc.running = true
  }

  function applyIdleWitness(text) {
    if (!root.amWriter()) return
    if (root.state.pausedBy !== "idle" || Model.isBreaking(root.state)) return
    var at = Date.now()
    root.now = at
    var shell = Model.parseIdleWitness(text)
    var quiet = root.probeArmedAt > 0 ? at - root.probeArmedAt : 0
    if (!Model.idlePauseShouldClear({
      monitorIdle: idleMonitor.isIdle,
      probeIdle: presenceProbe.isIdle,
      shellKnown: shell.shellKnown,
      shellInCycle: shell.shellInCycle,
      sessionLocked: shell.sessionLocked,
      resumeSeen: root.idleResumeSeen,
      probeSawIdle: root.probeSawIdle,
      probeQuietMs: quiet
    })) return
    root.idleResumeSeen = false
    root.probeSawIdle = false
    root.probeArmedAt = 0
    // The interval, not the break length: only an absence as long as a whole
    // work cycle is evidence that a break actually happened.
    root.commit(Model.endIdle(root.state, at, root.intervalMs))
  }

  IdleMonitor {
    id: idleMonitor
    // Enabled on every instance so the binding stays simple; the handler is
    // what defers to the writer.
    enabled: root.pauseWhenIdle
    timeout: root.idleGraceSeconds
    respectInhibitors: true
    onIsIdleChanged: {
      if (!root.amWriter() || !root.pauseWhenIdle) return
      var at = Date.now()
      root.now = at
      if (idleMonitor.isIdle) {
        root.idleResumeSeen = false
        // Going idle during a break is the break working. Leave it alone.
        if (Model.isBreaking(root.state)) return
        root.commit(Model.pause(root.state, at, "idle"))
      } else if (root.state.pausedBy === "idle") {
        // Not cleared here. This edge is also the screensaver starting, and
        // the notification will stay not-idle for the whole grace period
        // afterwards. reconcileIdle() asks the shell before it writes.
        root.idleResumeSeen = true
        root.reconcileIdle()
      }
    }
  }

  IdleMonitor {
    id: presenceProbe
    // Timeout stays under Model.IDLE_PROBE_WAIT_MS. Armed only while an idle
    // pause is no longer backed by the main notification, so a seat that is
    // still empty reports idle within a second and a single later input can
    // clear the label without a stretch of uninterrupted typing.
    enabled: root.pauseWhenIdle && root.state.pausedBy === "idle"
             && !Model.isBreaking(root.state) && !idleMonitor.isIdle
    timeout: 1
    respectInhibitors: true
    onEnabledChanged: {
      root.probeSawIdle = false
      root.probeArmedAt = enabled ? Date.now() : 0
    }
    onIsIdleChanged: {
      if (!presenceProbe.enabled) return
      if (presenceProbe.isIdle) {
        root.probeSawIdle = true
        return
      }
      // Resumed after this probe had fired: one input, not a fresh notification.
      if (root.probeSawIdle) root.reconcileIdle()
    }
  }

  // One read of the two witnesses, and only while a clear is plausible.
  // Polling them on every countdown tick would be a process a second for
  // the whole day.
  Process {
    id: idleWitnessProc
    command: ["bash", "-c", "omarchy-shell idle status && echo LOCK:$(omarchy-shell lock isLocked)"]
    stdout: StdioCollector { id: idleWitnessOut; waitForEnd: true }
    onExited: function(exitCode) {
      root.applyIdleWitness(exitCode === 0 ? idleWitnessOut.text : "")
    }
  }

  Process {
    id: fullscreenProbe
    command: ["hyprctl", "-j", "activewindow"]
    stdout: StdioCollector { id: fullscreenOut; waitForEnd: true }
    onExited: function(exitCode) {
      root.applyFullscreenProbe(exitCode === 0 ? fullscreenOut.text : "")
    }
  }

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  // Every action ends in one atomic write that all instances read back, so
  // these route to whichever instance owns the target rather than being
  // broadcast to all of them — a skip fanned out per monitor would be
  // recorded once per screen.
  IpcHandler {
    target: "shilai_li.eye-break"

    function pause(): void { root.pauseTimer() }
    function resume(): void { root.resumeTimer() }
    function toggle(): void { root.togglePanel() }
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function togglePause(): void { root.togglePause() }
    function breakNow(): void { root.breakNow() }
    function skip(): void { root.skipCycle() }
    function reset(): void { root.restartCycle() }
    function status(): string { return root.statusJson() }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.vertical ? "" : root.displayText
    foreground: root.glyphColor
    dimmed: root.dimmed
    labelVisible: !root.vertical
    hasVisualContent: root.vertical ? root.verticalLines.length > 0 : text !== ""
    fixedHeight: root.vertical ? root.verticalLines.length * Style.bar.iconSlot : -1
    horizontalMargin: 8.75
    verticalPadding: 8.75
    tooltipText: Model.tooltipFor(root.status, root.remainingMs, root.intervalMinutes, root.breakSeconds,
                                  Model.statsFor(root.state.history, root.now, root.intervalMs))

    onPressed: function(b) {
      if (b === Qt.RightButton) root.togglePause()
      else if (b === Qt.MiddleButton) root.breakNow()
      else root.togglePanel()
    }

    Column {
      visible: root.vertical
      anchors.fill: parent

      Repeater {
        model: root.verticalLines

        OpticalGlyph {
          required property string modelData
          width: button.width
          height: Style.bar.iconSlot
          text: modelData
          fontFamily: button.fontFamily
          fontSize: button.fontSize
          color: root.glyphColor
        }
      }
    }
  }
}
