.pragma library
.import "kit/I18n.js" as I18n
.import "Strings.js" as Strings

// Pure logic of the Cooling widget: discovery, readings, levels and texts.
// No QML here, so tests run it in plain Node.

var GROUP_ORDER = ["cpu", "gpu", "ssd", "board", "other"]
var GROUP_KEYS = { cpu: "groupCpu", gpu: "groupGpu", ssd: "groupSsd", board: "groupBoard", other: "groupOther" }

function config(raw) {
  return { lang: I18n.resolve(raw && raw.language, raw && raw.locale, Strings.langs, { "русский": "ru", english: "en" }) }
}
function tr(cfg, key, params) { return I18n.t(Strings.tables, cfg.lang, key, params) }
function count(cfg, key, n) { return I18n.count(Strings.tables, cfg.lang, key, n) }

// discover.py's answer; null when it is not one.
function parseDiscovery(raw) {
  var d
  try { d = JSON.parse(String(raw || "")) } catch (e) { return null }
  if (!d || !Array.isArray(d.fans) || !Array.isArray(d.temps)) return null
  return { fans: d.fans, temps: d.temps, gpus: Array.isArray(d.gpus) ? d.gpus : [], profiles: d.profiles === true,
           platform: typeof d.platform === "string" ? d.platform : null,
           throttle: typeof d.throttle === "string" ? d.throttle : null,
           maxFan: typeof d.maxFan === "string" ? d.maxFan : null,
           helper: d.helper === true }
}

// A sysfs number, or null for an empty or broken read.
function reading(text) {
  var n = parseInt(String(text || "").trim(), 10)
  return isFinite(n) ? n : null
}

// "88°"
function deg(t) { return t === null || t === undefined ? "—" : Math.round(t) + "°" }

// Temperatures by group: [{ group, main, hottest, crit }] in degrees,
// in a fixed order. The CPU's main figure is its package (or Tctl), the
// hottest core beside it; other groups show their hottest sensor.
function groups(temps, values) {
  var by = {}
  for (var i = 0; i < temps.length; i++) {
    var v = values[i]
    if (v === null || v === undefined) continue
    var t = temps[i]
    var g = by[t.group] || (by[t.group] = { group: t.group, main: null, hottest: null, crit: null })
    var c = v / 1000
    if (g.hottest === null || c > g.hottest) g.hottest = c
    if (/^(Package id|Tctl|Tdie|Composite|edge)/.test(t.label)) g.main = c
    if (t.crit !== null && t.crit !== undefined) g.crit = g.crit === null ? t.crit : Math.min(g.crit, t.crit)
  }
  var out = []
  for (var k = 0; k < GROUP_ORDER.length; k++) {
    var gg = by[GROUP_ORDER[k]]
    if (!gg) continue
    if (gg.main === null) gg.main = gg.hottest
    out.push(gg)
  }
  return out
}

// The processor jumps 20-40 degrees within a second whenever one core works hard,
// so one reading says little. Readings of the last MEAN_MS: { at, t }.
var SHOWN_MS = 10000
var MEAN_MS = 30000

function addReading(list, at, t) {
  if (t === null || t === undefined) return list
  var last = list.length ? list[list.length - 1] : null
  // After a sleep the old ones are from another time.
  if (last && (at < last.at || at - last.at > MEAN_MS)) list = []
  return list.filter(function(r) { return at - r.at <= MEAN_MS }).concat([{ at: at, t: t }])
}

// The mean over the last `ms`, each reading weighted by how long it stood (the
// polling is faster while the popup is open). null when nothing was read.
function meanOver(list, ms) {
  if (list.length === 0) return null
  var end = list[list.length - 1].at
  var sum = 0, time = 0
  for (var i = 1; i < list.length; i++) {
    if (end - list[i].at >= ms) continue
    var from = Math.max(list[i - 1].at, end - ms)
    sum += list[i].t * (list[i].at - from)
    time += list[i].at - from
  }
  return time > 0 ? sum / time : list[list.length - 1].t
}

// The mean Auto decides by: null until most of the window has been seen.
function steadyTemp(list) {
  if (list.length < 2 || list[list.length - 1].at - list[0].at < MEAN_MS * 0.8) return null
  return meanOver(list, MEAN_MS)
}

// The temperature "hot" starts at.
function hotFrom(cpu) { return cpu && cpu.crit ? Math.min(90, cpu.crit - 10) : 90 }

// The last 10 minutes: one point every SAMPLE_SEC seconds, { at, t, slowMs }.
// After a sleep the old points are from another time and are dropped.
var SAMPLE_SEC = 5
var SAMPLES = 121

function addSample(list, at, t, slowMs) {
  var last = list.length ? list[list.length - 1] : null
  var kept = last && Math.abs(at - last.at) > 60000 ? [] : list.slice(-(SAMPLES - 1))
  return kept.concat([{ at: at, t: t, slowMs: slowMs }])
}

// The chart's share of its height: 30° at the bottom, the processor's limit at the top.
function chartShare(t, cpu) {
  var top = cpu && cpu.crit ? Math.max(cpu.crit, hotFrom(cpu) + 5) : 100
  return Math.max(0, Math.min(1, (t - 30) / (top - 30)))
}

// "peak 97° · slowed 12 s"; the second part only when it happened.
function historyHint(cfg, list) {
  if (list.length < 2) return ""
  var peak = Math.max.apply(null, list.map(function(s) { return s.t }))
  var out = tr(cfg, "peak", { t: deg(peak) })
  var from = list[0].slowMs, to = list[list.length - 1].slowMs
  var sec = from === null || to === null ? 0 : Math.round((to - from) / 1000)
  return sec >= 1 ? out + " · " + tr(cfg, "slowed", { n: sec }) : out
}

// cool / warm / hot for the processor: hot near its limit (or 90°), warm from 75°.
function level(cpu) {
  if (!cpu || cpu.main === null) return "calm"
  var hot = hotFrom(cpu)
  var t = Math.max(cpu.main, cpu.hottest || 0)
  return t >= hot ? "hot" : t >= 75 ? "warm" : "calm"
}

function kitLevel(l) { return l === "hot" ? "bad" : l === "warm" ? "warn" : "good" }

// Fans with their share of the fastest speed any of them reached (a fan's own
// maximum is rarely known), so a slower fan reads as slower.
function fanRows(cfg, fans, values, peaks) {
  var out = []
  var peak = 1
  for (var j = 0; j < fans.length; j++)
    peak = Math.max(peak, peaks[fans[j].path] || 0, values[j] || 0)
  for (var i = 0; i < fans.length; i++) {
    var rpm = values[i]
    if (rpm === null || rpm === undefined) continue
    out.push({ label: tr(cfg, "fan", { n: out.length + 1 }), rpm: rpm,
               text: rpm > 0 ? tr(cfg, "rpm", { n: rpm }) : tr(cfg, "stopped"), fraction: rpm / peak })
  }
  return out
}

function groupLabel(cfg, g) { return tr(cfg, GROUP_KEYS[g] || "groupOther") }

function headerSay(cfg, fans) {
  if (fans.length === 0) return tr(cfg, "noFans")
  var moving = fans.filter(function(f) { return f.rpm > 0 })
  var word = count(cfg, "fansN", fans.length)
  if (moving.length === 0) return tr(cfg, "fansIdle", { fans: word })
  return tr(cfg, "fansSay", { fans: word, rpm: moving.map(function(f) { return f.rpm }).join(" · ") })
}

// Closed, only the processor is read: the tooltip says what is fresh.
function tooltip(cfg, cpu) {
  return tr(cfg, "tipBar", { t: deg(cpu ? cpu.main : null) })
}

// `powerprofilesctl list`: "* performance:" marks the active one. Every
// profile the daemon offers is kept, whatever this machine calls it.
function parseProfiles(text) {
  var out = { active: "", available: [] }
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var m = lines[i].match(/^(\*?)\s*([a-z][a-z-]*):\s*$/)
    if (!m) continue
    out.available.push(m[2])
    if (m[1] === "*") out.active = m[2]
  }
  // Quietest first: the daemon lists them loudest first.
  out.available.sort(function(a, b) { return rank(a) - rank(b) })
  return out
}

// Known names from quiet to loud; an unknown one goes in the middle.
var RANK = { "cool": 0, "low-power": 1, "power-saver": 1, "quiet": 1, "balanced": 2, "balanced-performance": 3, "performance": 4 }
function rank(name) { return RANK[name] !== undefined ? RANK[name] : 2.5 }

// The words for a mode; a name nobody taught us is shown as the system says it.
var LABELS = { "cool": "modeCool", "low-power": "modeQuiet", "power-saver": "modeQuiet", "quiet": "modeQuiet",
               "balanced": "modeBalanced", "balanced-performance": "modeBalancedPerf", "performance": "modePerformance",
               "auto": "modeAuto", "max": "modeMax" }
function modeLabel(cfg, name) {
  return LABELS[name] ? tr(cfg, LABELS[name]) : String(name).charAt(0).toUpperCase() + String(name).slice(1)
}

// The buttons this machine can have: Auto when there are two profiles to
// choose between, every profile, Max when a full-speed switch exists.
function modes(available, hasMax) {
  var out = available.length >= 2 ? ["auto"] : []
  out = out.concat(available)
  if (hasMax) out.push("max")
  return out
}

// platform_profile (readable without root) -> the daemon's name for it.
function profileFromPlatform(text, available) {
  var p = String(text || "").trim()
  if (!p) return ""
  if (available.indexOf(p) >= 0) return p
  var quiet = { "quiet": 1, "low-power": 1, "cool": 1 }
  if (quiet[p]) return available.filter(function(a) { return rank(a) <= 1 })[0] || ""
  if (p === "balanced-performance") return available.indexOf("balanced") >= 0 ? "balanced" : ""
  return ""
}

// Auto: on external power always Performance; on battery the quietest profile
// while the computer rests, the middle one while it works. null = no reason to change.
//   cpu: degrees, load: 1-minute load average, cpus: how many, onAc: charger plugged in
function autoTarget(cpu, load, cpus, available, onAc) {
  if (available.length < 2) return null
  // Balanced on the charger slowed the computer down for a week unnoticed.
  if (onAc && available.indexOf("performance") >= 0) return "performance"
  var quiet = available[0]
  var busyOne = available.indexOf("balanced") >= 0 ? "balanced" : available[Math.min(1, available.length - 1)]
  var share = cpus > 0 ? load / cpus : 0
  if (share > 0.5 || (cpu !== null && cpu >= 70)) return busyOne
  if (share < 0.25 && (cpu === null || cpu < 60)) return quiet
  return null
}

// Auto and the fans: full speed when the processor stays hot, back to automatic
// once it has cooled and they ran at least a minute, so they do not flip to and fro.
//   full: at full speed now, mean: steadyTemp, ranMs: how long they have been.
// "max", "auto" or null = leave them.
var FANS_FULL_FROM = 75
var FANS_AUTO_FROM = 60
var FANS_MIN_MS = 60000
// Whether the popup asks if Auto may run the fans: only with the helper in place
// and Auto on. A yes ends it for good; after a no, the next click on Auto asks again.
function askAutoFans(canRun, autoPicked, allowed, answered, again) {
  return canRun && autoPicked && !allowed && (again || !answered)
}

function autoFans(full, mean, ranMs) {
  if (mean === null) return null
  if (!full) return mean >= FANS_FULL_FROM ? "max" : null
  return mean <= FANS_AUTO_FROM && ranMs >= FANS_MIN_MS ? "auto" : null
}

// Only the charger's Performance is set without waiting. A machine without that
// profile rests and works on the charger as on battery, so it waits there too.
function autoAtOnce(target, onAc) { return onAc && target === "performance" }

// /sys/devices/system/cpu/online "0-15" or "0,2-5" -> how many.
function cpuCount(text) {
  var n = 0
  var parts = String(text || "").trim().split(",")
  for (var i = 0; i < parts.length; i++) {
    var r = parts[i].split("-").map(Number)
    if (r.length === 2 && isFinite(r[0]) && isFinite(r[1])) n += r[1] - r[0] + 1
    else if (r.length === 1 && isFinite(r[0]) && parts[i] !== "") n += 1
  }
  return n
}

// POSIX single-quoting: any string becomes one shell word.
function shellQuote(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'" }

