import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import { load } from "./loader.mjs"

const M = load("Model.js")
const en = M.config({ language: "en" })
const ru = M.config({ language: "ru" })
const plain = x => JSON.parse(JSON.stringify(x))
const temps = [
  { group: "cpu", label: "Package id 0", crit: 100 }, { group: "cpu", label: "Core 0", crit: 100 },
  { group: "ssd", label: "Composite", crit: null }, { group: "board", label: "acpitz", crit: null }
]

test("groups: package leads the processor, the hottest core beside it, fixed order", () => {
  const g = plain(M.groups(temps, [80000, 91000, 58850, null]))
  assert.deepEqual(g.map(x => x.group), ["cpu", "ssd"])
  assert.equal(g[0].main, 80)
  assert.equal(g[0].hottest, 91)
  assert.equal(g[0].crit, 100)
  assert.equal(g[1].main, 58.85)
})

test("level: hot near the limit or a hot core, warm from 75", () => {
  assert.equal(M.level({ main: 60, hottest: 62, crit: 100 }), "calm")
  assert.equal(M.level({ main: 78, hottest: 80, crit: 100 }), "warm")
  assert.equal(M.level({ main: 85, hottest: 91, crit: 100 }), "hot")
  assert.equal(M.level({ main: 82, hottest: 82, crit: 90 }), "hot")
  assert.equal(M.level(null), "calm")
  assert.equal(M.kitLevel("hot"), "bad")
})

test("fan rows: share of the fastest speed seen, words for a stopped fan", () => {
  const fans = [{ path: "/a" }, { path: "/b" }, { path: "/c" }]
  const rows = plain(M.fanRows(ru, fans, [5000, 0, null], { "/a": 6000 }))
  assert.equal(rows.length, 2)
  assert.equal(rows[0].text, "5000 об/мин")
  assert.equal(rows[0].fraction, 5000 / 6000)
  assert.equal(rows[1].label, "Вентилятор 2")
  assert.equal(rows[1].text, "стоит")
  const two = plain(M.fanRows(en, fans.slice(0, 2), [5000, 4000], {}))
  assert.equal(two[1].fraction, 0.8, "the slower fan is measured against the faster one")
  assert.equal(M.headerSay(ru, rows), "2 вентилятора · 5000\u00a0об/\u2060мин")
  assert.equal(M.headerSay(en, []), "Linux sees no fans on this computer")
  assert.equal(M.headerSay(en, [rows[1]]), "1 fan · stopped")
})

test("profiles: whatever the daemon offers, quietest first", () => {
  const p = plain(M.parseProfiles("* performance:\n    CpuDriver: intel_pstate\n    Degraded:   no\n\n  balanced:\n  power-saver:\n"))
  assert.deepEqual(p, { active: "performance", available: ["power-saver", "balanced", "performance"] })
  assert.deepEqual(plain(M.parseProfiles("  balanced:\n* low-power:\n")).available, ["low-power", "balanced"])
  assert.deepEqual(plain(M.parseProfiles("")), { active: "", available: [] })
})

test("modes follow the machine: Auto from two profiles, Max only with a switch", () => {
  assert.deepEqual(plain(M.modes(["power-saver", "balanced", "performance"], true)), ["auto", "power-saver", "balanced", "performance", "max"])
  assert.deepEqual(plain(M.modes(["balanced"], false)), ["balanced"])
  assert.deepEqual(plain(M.modes([], false)), [])
  assert.equal(M.modeLabel(ru, "power-saver"), "Тихо")
  assert.equal(M.modeLabel(ru, "cool"), "Прохладно")
  assert.equal(M.modeLabel(en, "turbo-ludicrous"), "Turbo-ludicrous")
})

test("the mode in force comes from platform_profile", () => {
  const av = ["power-saver", "balanced", "performance"]
  assert.equal(M.profileFromPlatform("quiet\n", av), "power-saver")
  assert.equal(M.profileFromPlatform("cool", av), "power-saver")
  assert.equal(M.profileFromPlatform("performance", av), "performance")
  assert.equal(M.profileFromPlatform("", av), "")
})

test("auto: performance on the charger; on battery quiet at rest, medium at work", () => {
  const av = ["power-saver", "balanced", "performance"]
  assert.equal(M.autoTarget(50, 1, 16, av), "power-saver")
  assert.equal(M.autoTarget(65, 12, 16, av), "balanced")
  assert.equal(M.autoTarget(80, 1, 16, av), "balanced")
  assert.equal(M.autoTarget(62, 6, 16, av), null, "in between: keep what is")
  assert.equal(M.autoTarget(50, 1, 16, ["balanced"]), null)
  assert.equal(M.autoTarget(50, 1, 16, av, true), "performance", "charger: always performance")
  assert.equal(M.autoTarget(80, 12, 16, av, true), "performance")
  assert.equal(M.autoTarget(50, 1, 16, ["power-saver", "balanced"], true), "power-saver", "no performance: battery rules")
  assert.equal(M.autoAtOnce("performance", true), true)
  assert.equal(M.autoAtOnce("power-saver", true), false, "no Performance on the charger: it waits 20 s, as on battery")
  assert.equal(M.autoAtOnce("performance", false), false)
  assert.equal(M.cpuCount("0-15"), 16)
  assert.equal(M.cpuCount("0,2-5"), 5)
})

test("readings and discovery parsing", () => {
  assert.equal(M.reading("5085\n"), 5085)
  assert.equal(M.reading(""), null)
  assert.equal(M.deg(88.4), "88°")
  assert.equal(M.deg(null), "—")
  assert.equal(M.parseDiscovery("x"), null)
  assert.equal(M.parseDiscovery('{"fans":[],"temps":[],"profiles":true}').profiles, true)
  const d = M.parseDiscovery('{"fans":[],"temps":[],"platform":"/p","maxFan":"/m","helper":true}')
  assert.deepEqual([d.platform, d.maxFan, d.helper], ["/p", "/m", true])
})

test("the manifest fits the marketplace limits", () => {
  const m = JSON.parse(fs.readFileSync(new URL("../manifest.json", import.meta.url)))
  assert.ok(m.description.length <= 500, "description " + m.description.length)
  assert.ok(m.name.length <= 120)
})

test("the last 10 minutes: even points, a fixed length, nothing from before a sleep", () => {
  let list = []
  for (let i = 0; i < 200; i++) list = M.addSample(list, i * 5000, 50 + (i === 150 ? 47 : 0), i * 100)
  assert.equal(list.length, M.SAMPLES)
  assert.equal(list[0].at, (200 - M.SAMPLES) * 5000)
  assert.equal(M.historyHint(en, list), "peak 97° · slowed 12 s")
  assert.equal(M.historyHint(ru, list), "пик 97° · тормозил 12 с")
  assert.equal(M.historyHint(en, list.map(s => ({ ...s, slowMs: null }))), "peak 97°", "no counter (AMD): only the peak")
  assert.equal(M.historyHint(en, list.map(s => ({ ...s, slowMs: 500 }))), "peak 97°", "it did not happen: not mentioned")
  assert.equal(M.historyHint(en, []), "")
  assert.equal(M.addSample(list, 200 * 5000 + 3600e3, 40, 0).length, 1, "woke up after an hour")
})

test("the chart runs from 30° to the processor's limit, the hot line inside it", () => {
  const cpu = { main: 60, hottest: 60, crit: 100 }
  assert.equal(M.chartShare(30, cpu), 0)
  assert.equal(M.chartShare(65, cpu), 0.5)
  assert.equal(M.chartShare(120, cpu), 1)
  assert.equal(M.hotFrom(cpu), 90)
  assert.equal(M.hotFrom({ main: 60, crit: 95 }), 85)
  assert.equal(M.hotFrom(null), 90)
  assert.ok(M.chartShare(M.hotFrom(cpu), cpu) < 1)
  assert.equal(M.level({ main: 90, hottest: 90, crit: 100 }), "hot")
})

test("one spike does not move the shown figure or Auto; steady heat does", () => {
  let list = []
  for (let s = 0; s <= 30; s += 3) list = M.addReading(list, s * 1000, s % 15 === 0 ? 92 : 55)
  assert.ok(M.steadyTemp(list) < 70)
  let hot = []
  for (let s = 0; s <= 30; s += 3) hot = M.addReading(hot, s * 1000, 88)
  assert.equal(M.steadyTemp(hot), 88)
  assert.equal(M.steadyTemp(hot.slice(0, 3)), null, "too little seen yet")
  assert.equal(M.addReading(hot, 500000, 50).length, 1, "after a sleep it starts anew")
  assert.equal(M.meanOver([], 1000), null)
})

test("auto fans: full when it stays hot, automatic once cool and a minute has passed", () => {
  assert.equal(M.autoFans(false, 85, 0), "max")
  assert.equal(M.autoFans(false, 66, 0), null)
  assert.equal(M.autoFans(false, null, 0), null)
  assert.equal(M.autoFans(true, 70, 999999), null, "in between: keep them")
  assert.equal(M.autoFans(true, 55, 30000), null, "not yet a minute")
  assert.equal(M.autoFans(true, 55, 60000), "auto")
})

test("the question about the fans: one yes ends it, after a no a click on Auto asks again", () => {
  assert.equal(M.askAutoFans(true, true, false, false, false), true)
  assert.equal(M.askAutoFans(true, true, false, true, false), false, "said no")
  assert.equal(M.askAutoFans(true, true, true, false, false), false, "allowed in 1.6.1")
  assert.equal(M.askAutoFans(true, true, false, true, true), true, "said no, clicked Auto again")
  assert.equal(M.askAutoFans(true, true, true, true, true), false, "one yes is enough")
  assert.equal(M.askAutoFans(false, true, false, false, true), false, "no helper")
  assert.equal(M.askAutoFans(true, false, false, false, true), false, "not Auto")
})
