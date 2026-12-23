import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "kit" as Kit
import "Model.js" as Model
import "kit/I18n.js" as I18n

// Cooling widget: the processor's temperature in the bar, coloured as it
// heats; the popup shows its last 10 minutes and lists every fan with its speed, the temperatures by group
// (processor, graphics, SSD, board) and the power mode (power-profiles-daemon,
// no root). Works with whatever hwmon reports; says so when there is no fan.
//
// Cost: discover.py runs once (and when the popup opens); then sensor files
// are re-read in place every `interval` seconds, no process: closed, only the
// processor's. A discrete GPU is read only while the popup is open, and never
// woken up from sleep. Auto runs powerprofilesctl only when it changes the mode.
//
//   left click   - open/close the popup
//   right click  - next power mode
//   popup keys   - 1/2/3 power mode, r look for sensors again, Esc
Panel {
  id: root
  moduleName: "ismoil.fans"
  ipcTarget: "ismoil.fans"
  manageIpc: false

  readonly property var cfg: Model.config({ language: setting("language", "auto"), locale: Qt.locale().name })
  readonly property int pollSeconds: Math.max(1, Number(setting("interval", 3)) || 3)
  readonly property bool vertical: bar ? bar.vertical : false
  readonly property string icon: "󰈐"

  function tr(key, params) { return Model.tr(cfg, key, params) }
  function localPath(url) { return decodeURIComponent(String(url).replace(/^file:\/\//, "")) }

  FileView { id: manifestFile; path: root.localPath(Qt.resolvedUrl("manifest.json")); blockLoading: true }
  readonly property string version: { try { return JSON.parse(manifestFile.text()).version || "" } catch (e) { return "" } }

  // ---------- state ----------
  property var found: null
  property string foundRaw: ""
  // The first poll reads everything once, so the state is true from the start.
  property bool polledOnce: false
  property var fanValues: []
  property var tempValues: []
  property var peaks: ({})
  property real gpuTemp: -1
  property bool gpuAsleep: false
  property var profiles: ({ active: "", available: [] })
  // "auto" (the widget picks quiet or medium) or "manual" (what was clicked stays).
  readonly property string modeSetting: String(setting("mode", "auto"))
  // Auto may start the root helper only after a separate yes: off until it is
  // given in the popup or the settings, also after an update.
  readonly property bool autoFansOn: setting("autoFans", false) === true
  onAutoFansOnChanged: {
    autoFansFailed = false
    // Turned off while Auto had the fans at full speed: give them back.
    if (!autoFansOn && modeSetting === "auto" && (maxOn || helperProc.running)) runHelper("auto")
  }
  // The popup asks for that yes once; a click on the lit Auto brings the question back.
  readonly property bool autoFansAnswered: setting("autoFansAnswered", false) === true
  property bool autoFansAgain: false
  readonly property bool autoFansAsking: Model.askAutoFans(!!(found && found.maxFan && found.helper), selected === "auto", autoFansOn, autoFansAnswered, autoFansAgain)
  function answerAutoFans(yes) {
    autoFansAgain = false
    saveSetting({ autoFans: yes, autoFansAnswered: true })
  }
  property string platformText: ""
  property string pwmText: ""
  property real load: 0
  property int cpus: 0
  // Auto changes the mode only after its reason held for 20 s.
  property string pending: ""
  property real pendingSince: 0
  // Each bar (one per monitor) waits a little differently, so the second one
  // sees the first one's switch instead of repeating it.
  readonly property int autoHold: 20000 + Math.round(Math.random() * 6000)
  // Any installed helper is used: a newer widget never asks for the password
  // again just because the helper got a new version. Only a missing helper,
  // or one that just failed (`helperFailed` holds its text until the file
  // changes), is installed anew.
  property string helperText: ""
  property string helperFailed: ""
  readonly property bool helperOk: helperText.indexOf("ismoil-fans-max") >= 0 && helperText !== helperFailed
  // Max was clicked while the helper was missing or old: the installer is
  // open, and Max turns on by itself once it is in place.
  property bool maxAfterInstall: false
  onMaxAfterInstallChanged: if (maxAfterInstall) installGiveUp.restart()
  // The installer window closed without a password: stop waiting for it.
  Timer { id: installGiveUp; interval: 180000; onTriggered: { root.maxAfterInstall = false; root.wanted = "" } }
  readonly property bool maxOn: pwmText.trim() === "on"
  readonly property string active: Model.profileFromPlatform(platformText, profiles.available) || profiles.active
  readonly property var modes: Model.modes(profiles.available, !!(found && found.maxFan))
  // The button just clicked shows at once; the system's answer replaces it
  // as soon as it is read (at the latest after 6 s).
  property string wanted: ""
  // Auto may run the fans at full speed itself, once allowed: that is still Auto, not Max.
  readonly property string fromSystem: maxOn && !(modeSetting === "auto" && autoFansOn) ? "max"
    : modeSetting === "auto" && modes.indexOf("auto") >= 0 ? "auto" : active
  readonly property string selected: wanted !== "" ? wanted : fromSystem
  // The system applies a mode a moment after the command returns: the click
  // stays lit until the system shows the same.
  onFromSystemChanged: if (fromSystem === wanted) wanted = ""

  Timer { id: wantedReset; interval: 6000; onTriggered: root.wanted = "" }

  readonly property var tempGroups: Model.groups(found ? found.temps : [], tempValues)
  readonly property var cpu: tempGroups.filter(function(g) { return g.group === "cpu" })[0] || tempGroups[0] || null
  // [{ at, t, slowMs }], the processor over the last 10 minutes, for the chart.
  property var history: []
  // A level line where "hot" starts, across the whole chart.
  readonly property var hotLine: { var h = Model.chartShare(Model.hotFrom(cpu), cpu), out = []; for (var i = 0; i < Model.SAMPLES; i++) out.push(h); return out }
  // The last half minute of readings: the bar and the header show the mean of
  // the last seconds, Auto decides by the whole of it. The chart keeps the peaks.
  property var readings: []
  readonly property var shownTemp: readings.length > 0 ? Model.meanOver(readings, Model.SHOWN_MS) : cpu ? cpu.main : null
  readonly property var fans: Model.fanRows(cfg, found ? found.fans : [], fanValues, peaks)
  readonly property string heat: Model.level(cpu ? { main: shownTemp, hottest: null, crit: cpu.crit } : null)
  readonly property string kitLevel: Model.kitLevel(heat)
  readonly property var nvidia: found ? found.gpus.filter(function(g) { return g.vendor === "nvidia" })[0] || null : null

  Kit.ThemePalette { id: themePalette }
  Kit.Look {
    id: skin
    textSize: String(root.setting("textSize", "Normal"))
    animations: root.setting("animations", true) !== false
    fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
    themeColors: themePalette.colors
  }
  readonly property color levelBase: heat === "hot" ? skin.themed("red", Commons.Color.urgent) : heat === "warm" ? skin.themed("yellow", "#d0a215") : Commons.Color.accent

  TextMetrics { id: valueMetrics; font.family: skin.fontFamily; font.pixelSize: skin.small; font.bold: true; font.features: { "tnum": 1 }; text: "00000 " + root.tr("rpm", { n: "" }) }

  // ---------- finding the sensors ----------
  Process {
    id: discoverProc
    command: ["python3", "-I", root.localPath(Qt.resolvedUrl("discover.py"))]
    running: true
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // Same answer as before: keep the sensor files as they are.
        if (text === root.foundRaw) return
        var d = Model.parseDiscovery(text)
        if (d) { root.foundRaw = text; root.found = d; root.readProfiles(); Qt.callLater(root.poll) }
      }
    }
  }

  // One FileView per sensor file, re-read in place.
  Instantiator {
    id: fanFiles
    model: root.found ? root.found.fans : []
    delegate: FileView { required property var modelData; path: modelData.path; blockLoading: true }
  }
  Instantiator {
    id: tempFiles
    model: root.found ? root.found.temps : []
    delegate: FileView { required property var modelData; path: modelData.path; blockLoading: true }
  }
  FileView { id: gpuRuntimeFile; path: root.nvidia ? root.nvidia.runtime : ""; blockLoading: true }
  // The mode in force and the full-speed switch: readable by anyone, so the
  // popup always shows what is true, whoever changed it.
  FileView { id: platformFile; path: root.found && root.found.platform ? root.found.platform : ""; blockLoading: true }
  FileView { id: throttleFile; path: root.found && root.found.throttle ? root.found.throttle : ""; blockLoading: true }
  // Written by the helper while Max is on, whatever the hardware.
  FileView { id: pwmFile; path: root.found && root.found.maxFan ? "/run/ismoil-fans/max" : ""; blockLoading: true; printErrors: false }
  FileView { id: loadFile; path: "/proc/loadavg"; blockLoading: true }
  FileView { id: helperFile; path: "/usr/local/libexec/ismoil-fans-max"; blockLoading: true; printErrors: false }
  FileView { id: onlineFile; path: "/sys/devices/system/cpu/online"; blockLoading: true; onLoaded: root.cpus = Model.cpuCount(text()) }

  // Re-reads the files `wanted(i)` picks; the others keep their last value.
  function readSome(inst, last, wanted) {
    var out = []
    for (var i = 0; i < inst.count; i++) {
      var f = inst.objectAt(i)
      if (!f || !wanted(i)) { out.push(last[i] === undefined ? null : last[i]); continue }
      f.reload()
      out.push(Model.reading(f.text()))
    }
    return out
  }

  // Closed, the bar needs the processor only: fan, SSD and board sensors are
  // slow to read (milliseconds each, on the GUI thread) and wait for the popup.
  function poll() {
    if (!found) return
    var busy = opened || wanted !== "" || !polledOnce
    polledOnce = true
    var temps = found.temps
    tempValues = readSome(tempFiles, tempValues, function(i) { return busy || temps[i].group === "cpu" })
    if (busy) {
      fanValues = readSome(fanFiles, fanValues, function() { return true })
      var p = Object.assign({}, peaks)
      var changed = false
      for (var i = 0; i < found.fans.length; i++) {
        var v = fanValues[i]
        if (v !== null && v > (p[found.fans[i].path] || 0)) { p[found.fans[i].path] = v; changed = true }
      }
      if (changed) peaks = p
    }
    if (cpu) readings = Model.addReading(readings, Date.now(), cpu.main)
    if (busy || modeSetting === "auto") readFansFull()
    // The mode in force and the load matter while Auto decides, or while seen.
    if (busy || modeSetting === "auto") {
      if (platformFile.path !== "") { platformFile.reload(); platformText = platformFile.text() }
      loadFile.reload()
      load = parseFloat(loadFile.text()) || 0
    }
    if (maxAfterInstall) {
      helperFile.reload()
      helperText = helperFile.text()
      if (helperOk) { maxAfterInstall = false; chooseMode("max") }
    }
    autoStep()
  }

  function readFansFull() {
    if (pwmFile.path === "") return
    pwmFile.reload()
    var was = maxOn
    pwmText = pwmFile.text()
    if (maxOn && !was) fullSince = Date.now()
  }

  // Auto and the fans, only when allowed (autoFansOn) and through the installed Max helper: Auto never
  // opens the installer, and after a failure it waits for a click on a mode.
  property real fullSince: 0
  property bool autoFansFailed: false
  function autoFansStep(mean) {
    if (!autoFansOn || autoFansFailed || helperProc.running || autoFansTurn.running || !found.maxFan) return
    if (Model.autoFans(maxOn, mean, Date.now() - fullSince)) { autoFansTurn.interval = 1 + Math.round(Math.random() * 2500); autoFansTurn.restart() }
  }

  // The bar on each monitor decides at the same moment. Each waits a different
  // while and looks again, so the second one sees the first one's switch.
  Timer {
    id: autoFansTurn
    onTriggered: {
      if (!root.autoFansOn || root.selected !== "auto" || helperProc.running) return
      root.readFansFull()
      var want = Model.autoFans(root.maxOn, Model.steadyTemp(root.readings), Date.now() - root.fullSince)
      if (!want) return
      if (!root.helperOk) { helperFile.reload(); root.helperText = helperFile.text() }
      if (root.helperOk) root.runHelper(want, true)
    }
  }

  // Auto: on the charger Performance at once, whoever changed it; on battery, or
  // where there is no Performance, quiet while the computer rests, medium while
  // it works, a change only after its reason held for 20 s.
  function autoStep() {
    if (selected !== "auto") { pending = ""; return }
    var mean = Model.steadyTemp(readings)
    autoFansStep(mean)
    if (setProc.running) { pending = ""; return }
    var onAc = !UPower.onBattery
    var target = Model.autoTarget(mean !== null ? mean : cpu ? cpu.main : null, load, cpus, profiles.available, onAc)
    if (!target || target === active) { pending = ""; return }
    if (Model.autoAtOnce(target, onAc)) { pending = ""; setProfile(target); return }
    if (pending !== target) { pending = target; pendingSince = Date.now(); return }
    if (Date.now() - pendingSince >= autoHold) { pending = ""; setProfile(target) }
  }

  function saveMode(value) { saveSetting({ mode: value }) }
  function saveSetting(change) {
    settings = Object.assign({}, settings, change)
    if (bar && bar.shell && typeof bar.shell.updateEntryInline === "function")
      bar.shell.updateEntryInline(moduleName, settings)
  }

  // A button: Auto, a profile of this machine, or Max.
  function chooseMode(m) {
    if (modes.indexOf(m) < 0) return
    autoFansFailed = false
    readFansFull()
    if (m !== "max") maxAfterInstall = false
    if (m === "max") {
      helperFile.reload()
      helperText = helperFile.text()
      if (!helperOk) { maxAfterInstall = true; wanted = "max"; installHelper(); return }
      wanted = "max"; wantedReset.restart()
      saveMode("manual")
      runHelper("max")
      if (profiles.available.indexOf("performance") >= 0) setProfile("performance")
      return
    }
    // Also while the helper still runs: it may be turning Max on right now.
    if (maxOn || helperProc.running) runHelper("auto")
    wanted = m; wantedReset.restart()
    if (m === "auto") { saveMode("auto"); pending = ""; Qt.callLater(poll); return }
    saveMode("manual")
    setProfile(m)
  }

  property string helperArg: ""
  property bool helperByAuto: false
  property string helperNext: ""
  function runHelper(arg, byAuto) {
    // One at a time: the last click made meanwhile runs next.
    if (helperProc.running) { helperNext = arg; return }
    helperArg = arg
    helperByAuto = byAuto === true
    helperProc.command = ["pkexec", "/usr/local/libexec/ismoil-fans-max", arg]
    helperProc.running = true
  }

  Process {
    id: helperProc
    stderr: StdioCollector { waitForEnd: true; onStreamFinished: if (text.trim() !== "") console.warn("ismoil.fans: helper:", text.trim()) }
    onExited: function(code) {
      // Max was clicked and the helper failed (an old one without the polkit
      // rule): put the current one in place once, then Max turns on. A failed
      // "auto" only logs: nothing is installed without a click on Max.
      if (root.helperNext !== "") { var next = root.helperNext; root.helperNext = ""; root.runHelper(next); return }
      if (code !== 0 && root.helperByAuto) root.autoFansFailed = true
      else if (code !== 0) {
        root.wanted = ""
        if (root.helperArg === "max" && root.helperFailed !== root.helperText) {
          root.helperFailed = root.helperText
          root.maxAfterInstall = true
          root.wanted = "max"
          root.installHelper()
        }
      }
      root.poll()
    }
  }

  function installHelper() {
    // No shell parses this argv; the launcher gives its one argument to bash -c: quoted for that.
    Util.execArgv(["omarchy-launch-floating-terminal-with-presentation", Model.shellQuote(root.localPath(Qt.resolvedUrl("helper/install.sh")))])
  }

  // The discrete GPU only while open, and only when it is awake: asking a
  // sleeping one wakes it, and it then drains the battery.
  function readGpu() {
    gpuRuntimeFile.reload()
    gpuAsleep = gpuRuntimeFile.text().trim() === "suspended"
    if (gpuAsleep || gpuProc.running) return
    gpuProc.running = true
  }

  Process {
    id: gpuProc
    command: ["nvidia-smi", "--query-gpu=temperature.gpu", "--format=csv,noheader,nounits"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: { var n = parseInt(text, 10); root.gpuTemp = isFinite(n) ? n : -1 }
    }
  }

  // ---------- power mode ----------
  function readProfiles() {
    if (!profilesProc.running) profilesProc.running = true
  }

  Process {
    id: profilesProc
    command: ["powerprofilesctl", "list"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.profiles = Model.parseProfiles(text) }
  }

  // powerprofilesctl says itself whether the mode exists: an instance that
  // never opened (the bar on another monitor) has no list yet and must still work.
  property string queued: ""
  function setProfile(name) {
    if (profiles.available.length > 0 && profiles.available.indexOf(name) < 0) return
    profiles = Object.assign({}, profiles, { active: name })
    // One at a time: the last choice made meanwhile runs next.
    if (setProc.running) { queued = name; return }
    setProc.command = ["powerprofilesctl", "set", name]
    setProc.running = true
  }

  // Right click: the next mode, Max left out (it may ask for a password).
  function nextProfile() {
    var list = modes.filter(function(m) { return m !== "max" })
    if (list.length === 0) return
    chooseMode(list[(list.indexOf(selected) + 1) % list.length])
  }

  Process {
    id: setProc
    stderr: StdioCollector { waitForEnd: true; onStreamFinished: if (text.trim() !== "") console.warn("ismoil.fans: powerprofilesctl:", text.trim()) }
    onExited: function(code) {
      if (code !== 0) { console.warn("ismoil.fans: powerprofilesctl set failed", code); root.wanted = "" }
      if (root.queued !== "") { var next = root.queued; root.queued = ""; root.setProfile(next) }
      else if (root.opened) root.readProfiles()
    }
  }

  // ---------- timers ----------
  Timer {
    // Fast for the moment a click waits for the system; not while an installer is open.
    interval: root.wanted !== "" && !root.maxAfterInstall ? 500 : root.opened ? Math.min(2000, root.pollSeconds * 1000) : root.pollSeconds * 1000
    running: root.found !== null
    repeat: true
    onTriggered: root.poll()
  }

  // Even steps whatever the polling does (it is faster while the popup is open):
  // the last reading, no extra sensor read, plus the kernel's slowed-down counter.
  Timer {
    interval: Model.SAMPLE_SEC * 1000
    running: root.found !== null
    repeat: true
    onTriggered: {
      if (!root.cpu || root.cpu.main === null) return
      if (throttleFile.path !== "") throttleFile.reload()
      root.history = Model.addSample(root.history, Date.now(), root.cpu.main, Model.reading(throttleFile.text()))
    }
  }

  Timer {
    interval: 5000
    running: root.opened && root.nvidia !== null
    repeat: true
    triggeredOnStart: true
    onTriggered: root.readGpu()
  }

  onOpenedChanged: {
    autoFansAgain = false
    if (!opened) return
    discoverProc.running = true
    readProfiles()
    poll()
  }

  IpcHandler {
    target: "ismoil.fans"
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function mode(name: string): void { root.chooseMode(name) }
    function nextMode(): void { root.nextProfile() }
    // What the widget sees, for checking it without opening the popup.
    function state(): string {
      return JSON.stringify({ modes: root.modes, selected: root.selected, active: root.active, maxOn: root.maxOn, autoFans: root.autoFansOn,
                              mode: root.modeSetting, cpu: root.cpu ? Math.round(root.cpu.main) : null, mean: Model.steadyTemp(root.readings), load: root.load, cpus: root.cpus })
    }
  }

  // ---------- bar ----------
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.icon
    labelText: root.vertical || !root.cpu ? "" : Model.deg(root.shownTemp)
    active: root.heat !== "calm"
    activeColor: root.levelBase
    // Omarchy 4.6 BarIconButton adds the label's width itself (fixedWidth = slotSize + labelExtent).
    slotSize: Style.bar.iconSlot
    tooltipText: root.opened ? "" : Model.tooltip(root.cfg, root.cpu ? { main: root.shownTemp } : null)
    onPressed: function(b) {
      if (b === Qt.RightButton) { root.readProfiles(); root.nextProfile() }
      else root.toggle()
    }
  }

  // ---------- popup ----------
  // The popup keeps the place it opened at while the bar changes under it.
  Kit.PopupAnchor { id: popupAnchor; target: button; open: root.opened }

  KeyboardPanel {
    id: panel
    anchorItem: popupAnchor
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(skin.popupWidth)
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight + skin.bottomPad)

    // Built the first time the popup opens, not at shell start on every monitor.
    content: Component {
      PanelKeyCatcher {
        id: keyCatcher
        anchors.fill: parent
        implicitHeight: column.implicitHeight
        onCloseRequested: root.close()
        onTabRequested: function(direction) { root.switchPanel(direction) }
        onTextKey: function(t) {
          t = I18n.latinKey(t)
          if (t === "r") discoverProc.running = true
          else if (t >= "1" && t <= "9" && Number(t) <= root.modes.length) root.chooseMode(root.modes[Number(t) - 1])
        }

        // Soft edges instead of a hard cut while there is more to scroll.
        Kit.ScrollFade { z: 1; anchors.fill: scroller; flick: scroller }

        Flickable {
          id: scroller
          anchors.fill: parent
          contentWidth: width
          contentHeight: column.implicitHeight + skin.bottomPad
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds
          clip: true

          Column {
            id: column
            width: scroller.width
            spacing: Style.space(12)

            Kit.Header {
              width: parent.width
              look: skin
              glyph: root.icon
              name: root.tr("title")
              value: root.cpu ? Model.deg(root.shownTemp) : "—"
              say: !root.found ? root.tr("reading") : Model.headerSay(root.cfg, root.fans)
              chip: root.cpu ? root.tr(root.heat) : ""
              tone: skin.levelFill(root.kitLevel)
              toneText: skin.levelText(root.kitLevel)
            }

            // ---------- Mode: whatever this computer offers ----------
            Kit.Section {
              visible: root.found !== null
              width: parent.width
              look: skin
              caption: root.tr("sectionMode")
              hint: root.modes.length > 0 ? root.tr("modeHint") : ""

              Text {
                visible: root.modes.length === 0
                width: parent.width
                textFormat: Text.PlainText
                text: root.tr("noModes")
                color: skin.dim
                font.family: skin.fontFamily
                font.pixelSize: skin.small
                wrapMode: Text.WordWrap
              }

              Flow {
                visible: root.modes.length > 0
                width: parent.width
                spacing: Style.space(6)

                Repeater {
                  model: root.modes
                  delegate: Kit.ActionButton {
                    required property var modelData
                    // Up to four share the line evenly; more keep their own width and wrap.
                    width: root.modes.length <= 4 ? (parent.width - parent.spacing * (root.modes.length - 1)) / root.modes.length : implicitWidth
                    look: skin
                    compact: true
                    text: Model.modeLabel(root.cfg, modelData)
                    selected: root.selected === modelData
                    danger: modelData === "max" && root.selected === "max"
                    onClicked: {
                      root.autoFansAgain = modelData === "auto" && root.selected === "auto" && !root.autoFansAsking
                      root.chooseMode(modelData)
                    }
                  }
                }
              }

              // Always one line kept for what the mode is doing, so picking a mode
              // (Auto adds a line, the others take it away) does not move the popup.
              Kit.Steady { id: modeNowHeld; value: Math.max(modeNow.implicitHeight, modeNowLine.lineSpacing) }
              FontMetrics { id: modeNowLine; font.family: skin.fontFamily; font.pixelSize: skin.small }

              Text {
                id: modeNow
                visible: root.modes.length > 0
                width: parent.width
                height: modeNowHeld.size
                textFormat: Text.PlainText
                text: root.selected === "max" && root.maxOn ? root.tr("maxNow")
                    : root.selected === "auto" && root.active !== "" ? root.tr(root.maxOn ? "autoFull" : "autoNow", { mode: Model.modeLabel(root.cfg, root.active).toLowerCase() }) : ""
                color: root.selected === "max" && root.maxOn ? skin.badText : skin.dim
                font.family: skin.fontFamily
                font.pixelSize: skin.small
                wrapMode: Text.WordWrap
              }

              // The separate yes for Auto and the root helper: asked once, when Auto is
              // on, and gone after the answer. A click on the lit Auto asks again.
              Text {
                visible: root.autoFansAsking
                width: parent.width
                textFormat: Text.PlainText
                text: root.tr("autoFansAsk")
                color: skin.ink
                font.family: skin.fontFamily
                font.pixelSize: skin.small
                wrapMode: Text.WordWrap
              }
              Kit.ActionRow {
                visible: root.autoFansAsking
                width: parent.width
                Kit.ActionButton { look: skin; compact: true; text: root.tr("autoFansAllow"); selected: root.autoFansOn; onClicked: root.answerAutoFans(true) }
                Kit.ActionButton { look: skin; compact: true; text: root.tr("autoFansForbid"); selected: root.autoFansAnswered && !root.autoFansOn; onClicked: root.answerAutoFans(false) }
              }

              Text {
                visible: root.maxAfterInstall
                width: parent.width
                textFormat: Text.PlainText
                text: root.tr("installing")
                color: skin.warnText
                font.family: skin.fontFamily
                font.pixelSize: skin.small
                wrapMode: Text.WordWrap
              }
            }

            // ---------- The last 10 minutes ----------
            Kit.Section {
              visible: root.cpu !== null
              width: parent.width
              look: skin
              caption: root.tr("sectionHistory")
              hint: Model.historyHint(root.cfg, root.history)

              Kit.AreaChart {
                width: parent.width
                look: skin
                live: root.opened
                capacity: Model.SAMPLES
                leftLabel: root.tr("chartAgo")
                rightLabel: root.tr("chartNow")
                series: [
                  { values: root.history.map(function(s) { return Model.chartShare(s.t, root.cpu) }), color: skin.accentFill, fill: true },
                  { values: root.hotLine, color: skin.bad, dashed: true, label: root.tr("chartHot", { t: Model.deg(Model.hotFrom(root.cpu)) }) }
                ]
              }
            }

            // ---------- Fans ----------
            Kit.Section {
              id: fanList
              visible: root.found !== null
              width: parent.width
              look: skin
              caption: root.tr("sectionFans")

              Text {
                visible: root.fans.length === 0
                width: parent.width
                textFormat: Text.PlainText
                text: root.tr("noFans")
                color: skin.dim
                font.family: skin.fontFamily
                font.pixelSize: skin.small
                wrapMode: Text.WordWrap
              }

              Repeater {
                model: root.fans.length  // a count: rows stay, only their numbers change, so the icon keeps spinning

                delegate: Item {
                  required property int index
                  readonly property var fan: root.fans[index] || ({ label: "", rpm: 0, text: "", fraction: 0 })
                  width: fanList.width - fanList.padding * 2
                  implicitHeight: fanLine.implicitHeight + Style.space(10)

                  Row {
                    id: fanLine
                    width: parent.width
                    spacing: Style.space(10)
                    anchors.verticalCenter: parent.verticalCenter

                    // Spins at a pace that follows the speed, only while it is seen.
                    Kit.Glyph {
                      id: blade
                      // Centred on its ink, so it spins in place instead of wobbling.
                      width: 2 * Math.round(skin.strong * 0.7)
                      height: width
                      text: root.icon
                      color: skin.accentText
                      fontFamily: skin.fontFamily
                      pixelSize: 2 * Math.round(skin.strong / 2)
                      anchors.verticalCenter: parent.verticalCenter
                      RotationAnimator on rotation {
                        running: root.opened && skin.motion && fan.rpm > 0
                        from: 0; to: 360; loops: Animation.Infinite
                        duration: Math.max(350, Math.min(3000, 3000000 / Math.max(1, fan.rpm)))
                      }
                    }

                    Column {
                      width: parent.width - blade.width - fanValue.width - parent.spacing * 2
                      spacing: Style.space(4)
                      anchors.verticalCenter: parent.verticalCenter

                      Text {
                        textFormat: Text.PlainText
                        text: fan.label
                        color: skin.ink
                        font.family: skin.fontFamily
                        font.pixelSize: skin.small
                      }
                      Kit.Meter { width: parent.width; look: skin; fraction: fan.fraction }
                    }

                    Text {
                      id: fanValue
                      width: valueMetrics.width
                      horizontalAlignment: Text.AlignRight
                      anchors.verticalCenter: parent.verticalCenter
                      textFormat: Text.PlainText
                      text: fan.text
                      color: skin.ink
                      font.family: skin.fontFamily
                      font.pixelSize: skin.small
                      font.bold: true
                      font.features: { "tnum": 1 }
                    }
                  }
                }
              }
            }

            // ---------- Temperatures ----------
            Kit.Section {
              id: tempList
              visible: root.found !== null
              width: parent.width
              look: skin
              caption: root.tr("sectionTemps")
              spacing: Style.spacing.labelGap

              Text {
                visible: root.tempGroups.length === 0 && !root.nvidia
                textFormat: Text.PlainText
                text: root.tr("noSensors")
                color: skin.dim
                font.family: skin.fontFamily
                font.pixelSize: skin.small
              }

              Repeater {
                model: root.tempGroups
                delegate: Kit.InfoPair {
                  required property var modelData
                  look: skin
                  label: Model.groupLabel(root.cfg, modelData.group)
                         + (modelData.group === "cpu" && modelData.hottest > modelData.main + 1 ? " · " + root.tr("hottest", { t: Model.deg(modelData.hottest) }) : "")
                  value: Model.deg(modelData.main)
                  valueColor: modelData.group === "cpu" ? skin.levelText(root.kitLevel) : skin.ink
                }
              }

              Kit.InfoPair {
                visible: root.nvidia !== null && (root.gpuAsleep || root.gpuTemp >= 0)
                look: skin
                label: root.tr("groupGpu") + " · NVIDIA"
                value: root.gpuAsleep ? root.tr("gpuAsleep") : Model.deg(root.gpuTemp)
                valueColor: root.gpuAsleep ? skin.dim : skin.ink
              }
            }

            Kit.Signature {
              width: parent.width
              look: skin
              widget: "cooling"
              extra: root.found ? root.tr("sensors").toLowerCase() + " " + (root.found.fans.length + root.found.temps.length) : ""
              version: root.version
            }
          }
        }
      }
    }
  }
}
