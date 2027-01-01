// Host tests for the WebUI code that builds root shell commands.
//   node tests/webui/webui_test.mjs <case> <scratch dir>
// The real webroot/js files are copied into the scratch dir (with a
// package.json marking them as ES modules) and imported with browser
// and KernelSU stand-ins: ksu.exec records every command it is given.
import { cpSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { join, dirname } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const [, , testCase, scratch] = process.argv
const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..')
const web = join(scratch, 'webroot')
mkdirSync(web, { recursive: true })
cpSync(join(root, 'webroot', 'js'), join(web, 'js'), { recursive: true })
cpSync(join(root, 'webroot', 'lang'), join(web, 'lang'), { recursive: true })
writeFileSync(join(web, 'package.json'), '{"type":"module"}\n')

const rejections = []
process.on('unhandledRejection', (e) => rejections.push(e))

// anything: a value every DOM access works on
const anything = new Proxy(function () {}, {
  get: (t, p) => (p === Symbol.toPrimitive ? () => '' : p === 'then' ? undefined : anything),
  set: () => true,
  apply: () => anything
})

const handlers = {}
const commands = []
let stateJson = '{}'
let moduleNamesStdout = ''
// when set, the module name command runs under sh with /data/adb/modules
// and /system/bin mapped into the scratch dir and PATH
let moduleNamesShell = false
// stdout of the language list (ls of webroot/lang), and the toasts shown
let langListStdout = ''
const toasts = []
let failing = null

globalThis.window = new Proxy({
  addEventListener: (name, fn) => { (handlers[name] ||= []).push(fn) },
  onceTrueEvent: () => {}
}, {
  get: (t, p) => (p in t ? t[p] : p in globalThis ? globalThis[p] : anything),
  set: (t, p, v) => { t[p] = v; globalThis[p] = v; return true }
})
// document: getElementById gives elements that keep their innerHTML,
// addEventListener records the handlers
const elements = {}
const documentHandlers = {}
const elementHandlers = {}
// when set, only the navbar button of this page is checked (whichCurrentPage)
let currentPage = null
const element = (id) => (elements[id] ||= new Proxy({ innerHTML: '' }, {
  get: (t, p) => (p === 'innerHTML' ? t.innerHTML : p === 'id' ? id :
    p === 'addEventListener' ? (name, fn) => { ((elementHandlers[id] ||= {})[name] ||= []).push(fn) } :
    p === 'removeEventListener' ? (name, fn) => { const l = (elementHandlers[id] || {})[name]; if (l && l.includes(fn)) l.splice(l.indexOf(fn), 1) } :
    p === 'hasAttribute' && currentPage ? (name) => name === 'checked' && id === `n_${currentPage}` : anything),
  set: (t, p, v) => { if (p === 'innerHTML') t.innerHTML = String(v); return true }
}))
globalThis.document = new Proxy({}, {
  get: (t, p) => (p === 'getElementById' ? element :
    p === 'addEventListener' ? (name, fn) => { (documentHandlers[name] ||= []).push(fn) } : anything)
})
globalThis.getComputedStyle = () => anything
globalThis.requestAnimationFrame = () => 0
globalThis.screen = { height: 0 }
// browser classes that webroot/js/pages/utils.js extends
for (const name of ['Window', 'Element', 'HTMLElement', 'NodeList', 'HTMLCollection', 'Document', 'EventTarget']) {
  globalThis[name] ||= class {}
}
globalThis.localStorage = { getItem: () => null, setItem: () => {} }
globalThis.fetch = async (url) => {
  const text = readFileSync(join(web, String(url)), 'utf8')

  return { json: async () => JSON.parse(text), text: async () => text }
}
globalThis.ksu = {
  exec: (command, options, callback) => {
    commands.push(command)
    let stdout = command.includes('state.json') ? stateJson : command.includes('module.prop') ? moduleNamesStdout :
      command.includes('webroot/lang') ? langListStdout : ''
    if (moduleNamesShell && command.includes('module.prop')) {
      stdout = execFileSync('sh', ['-c', command.replaceAll('/data/adb/modules/', `${scratch}/modules/`).replaceAll('/system/bin/', '')]).toString()
    }
    const errno = failing && command.includes(failing) ? 1 : 0
    setTimeout(() => globalThis[callback](errno, errno ? '' : stdout, ''), 0)
  },
  toast: (message) => { toasts.push(message) },
  fullScreen: () => {}
}

const pageLoader = await import(pathToFileURL(join(web, 'js', 'pages', 'pageLoader.js')))
const settle = () => new Promise((resolve) => setTimeout(resolve, 50))

// sh -c on the command, with the redirect target swapped for a file in the scratch dir
const runShell = (command, out) => execFileSync('sh', ['-c', command.replace('/data/adb/rezygisk/webui_error.log', out)])

function fail(message) {
  console.log(message)
  process.exit(1)
}

async function errorLog(kind, event, wantText) {
  await settle()
  commands.length = 0
  for (const fn of handlers[kind] || []) fn(event)
  await settle()

  const command = commands.find((c) => c.includes('webui_error.log'))
  if (!command) fail(`no log command for ${kind}`)

  const quoted = `'${wantText.replace(/'/g, "'\\''")}'`
  const wantCommand = `printf '%s\\n' ${quoted} > /data/adb/rezygisk/webui_error.log`
  if (command !== wantCommand) fail(`command:  ${command}\nexpected: ${wantCommand}`)

  const out = join(scratch, `${kind}.log`)
  try {
    runShell(command, out)
  } catch (e) {
    fail(`command failed: ${command}`)
  }
  const got = readFileSync(out, 'utf8')
  if (got !== wantText + '\n') fail(`command: ${command}\nlogged:   ${JSON.stringify(got)}\nexpected: ${JSON.stringify(wantText + '\n')}`)
}

const nasty = `it's "quoted" $(touch ${scratch}/pwned) \`touch ${scratch}/pwned\` back\\slash\nline two`

function divParent(html, id) {
  // the class of the div that directly holds the element with this id (null: not found)
  const stack = []
  for (const m of html.matchAll(/<div\b([^>]*)>|<\/div>/g)) {
    if (m[0] === '</div>') { stack.pop(); continue }
    if (m[1].includes(`id="${id}"`)) return stack.length ? stack[stack.length - 1] : ''
    stack.push((m[1].match(/class="([^"]*)"/) || [, ''])[1])
  }

  return null
}

switch (testCase) {
  case 'error_log_literal': {
    const stack = `Error: ${nasty}\n    at load (js/pages/home/index.js:1:1)`
    await errorLog('error', { message: nasty, error: { stack } }, `Error: ${nasty}\n\n${stack}`)
    break
  }
  case 'error_log_no_error_object': {
    await errorLog('error', { message: 'Script error.', error: null }, 'Error: Script error.\n\n')
    break
  }
  case 'rejection_log_literal': {
    await errorLog('unhandledrejection', { reason: nasty }, `Error (Unhandled Rejection): ${nasty}\n\n`)
    break
  }
  case 'module_ids_validated': {
    stateJson = JSON.stringify({
      rezygiskd: { 64: { modules: ['example_module', `bad"; touch ${scratch}/pwned; "`, 'other.module-2'] } }
    })
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    commands.length = 0
    await modules.loadOnceView()
    await settle()

    const command = commands.find((c) => c.includes('module.prop'))
    if (!command) fail('no module name command')
    if (command.includes('pwned') || !command.includes('/data/adb/modules/example_module/module.prop') ||
        !command.includes('/data/adb/modules/other.module-2/module.prop')) fail(`command: ${command}`)
    break
  }
  case 'module_names_in_order': {
    // each module shows its own name; a module without one shows its id
    const props = {
      noname_mod: 'id=noname_mod\n',
      named_mod: 'id=named_mod\nname=Named Module\n',
      'other.module-2': 'id=other.module-2\nname=Other\nname=Second\n'
    }
    for (const [id, prop] of Object.entries(props)) {
      mkdirSync(join(scratch, 'modules', id), { recursive: true })
      writeFileSync(join(scratch, 'modules', id, 'module.prop'), prop)
    }
    const ids = ['noname_mod', 'named_mod', 'bad"id', 'missing_mod', 'other.module-2']
    stateJson = JSON.stringify({ rezygiskd: { 64: { modules: ids } } })
    moduleNamesShell = true
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    await modules.loadOnceView()
    await settle()

    const html = elements.modules_list ? elements.modules_list.innerHTML : ''
    const shown = [...html.matchAll(/font-size: 1\.1em;">([^<]*)</g)].map((m) => m[1])
    const want = ['noname_mod', 'Named Module', 'bad&quot;id', 'missing_mod', 'Other']
    if (JSON.stringify(shown) !== JSON.stringify(want)) fail(`shown:    ${JSON.stringify(shown)}\nexpected: ${JSON.stringify(want)}`)
    break
  }
  case 'first_view_after_switch_once': {
    // initializePage cut from the real pageLoader.js: Modules shown for the first time after a
    // language switch lists each module once (its update and first-view renders both filled
    // the list); a page already shown still gets its update exactly once
    const src = readFileSync(join(web, 'js', 'pages', 'pageLoader.js'), 'utf8')
    const a = src.indexOf('async function initializePage')
    const b = src.indexOf('\nfunction unuseHTML', a)
    if (a === -1 || b === -1) fail('initializePage not found in pageLoader.js')
    const make = new Function('importPageJS', 'sufferedUpdate', 'loadedPageView', 'hotReloadStrings', 'solveStrings', 'applyHTMLChanges',
      `${src.slice(a, b)}\nreturn initializePage`)
    const same = async (html) => html
    stateJson = JSON.stringify({ rezygiskd: { 64: { modules: ['example_a', 'example_b'] } } })
    moduleNamesStdout = 'N:Example A\nN:Example B\n'
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    // after setLanguage: no page has had its update; Modules never shown
    const first = make(async () => modules, [], [], same, same, () => {})
    await first('modules', { innerHTML: '' })
    await settle()
    await settle()
    const html = elements.modules_list ? elements.modules_list.innerHTML : ''
    const cards = (html.match(/class="dim card"/g) || []).length
    if (cards !== 2) fail(`first view after a language switch: ${cards} module cards for 2 modules`)

    // control: a page already shown gets onceViewAfterUpdate once
    const calls = { update: 0, first: 0 }
    const page = { onceViewAfterUpdate: () => { calls.update++ }, loadOnceView: () => { calls.first++ }, load: () => {} }
    const again = make(async () => page, [], ['modules'], same, same, () => {})
    await again('modules', { innerHTML: '' })
    if (calls.update !== 1 || calls.first !== 0) fail(`page shown before: ${calls.update} update(s), ${calls.first} first view(s)`)
    break
  }
  case 'module_names_escaped': {
    stateJson = JSON.stringify({ rezygiskd: { 64: { modules: ['example_module'] } } })
    moduleNamesStdout = `N:<img src=x onerror="ksu.exec('reboot')"> & Example\n`
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    await modules.loadOnceView()
    await settle()

    const html = elements.modules_list ? elements.modules_list.innerHTML : ''
    if (!html.includes('&lt;img src=x onerror=&quot;ksu.exec(&#39;reboot&#39;)&quot;&gt; &amp; Example') || html.includes('<img')) fail(`modules_list: ${html}`)
    break
  }
  case 'home_zygote64_not_injected': {
    // a 64-bit zygote the monitor reports as not injected is shown as such
    stateJson = JSON.stringify({ root: 'Magisk', monitor: { state: '0' }, rezygiskd: { 64: { state: 1, modules: [] } }, zygote: { 64: 0 } })
    // the browser exposes elements with an id as globals
    globalThis.loading_screen = { style: {} }
    const home = await import(pathToFileURL(join(web, 'js', 'pages', 'home', 'index.js')))
    rejections.length = 0
    await home.loadOnceView()
    await settle()
    if (rejections.length) fail(`page update failed: ${rejections[0]}`)

    const strings = JSON.parse(readFileSync(join(web, 'lang', 'en_US.json'), 'utf8'))
    const want = strings.pages.home.info.zygote.notInjected
    const got = elements.zygote64_status ? elements.zygote64_status.innerHTML : ''
    if (got !== want) fail(`zygote64 status: ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`)
    break
  }
  case 'daemon_reason_shown': {
    // why a ReZygiskd is not running (state.json rezygiskd.<bit>.reason) is shown on Home as
    // text; a running daemon and a daemon without a reason add nothing
    globalThis.loading_screen = { style: {} }
    const home = await import(pathToFileURL(join(web, 'js', 'pages', 'home', 'index.js')))
    stateJson = JSON.stringify({
      root: 'Magisk', monitor: { state: '0' },
      rezygiskd: { 64: { state: 0, reason: 'exited: <img src=x onerror=alert(1)> & "quoted"', modules: [] }, 32: { state: 1, reason: 'old', modules: [] } },
      zygote: { 64: 0, 32: 1 }
    })
    rejections.length = 0
    await home.loadOnceView()
    await settle()
    if (rejections.length) fail(`page update failed: ${rejections[0]}`)
    const want = 'ReZygiskd 64-bit: exited: &lt;img src=x onerror=alert(1)&gt; &amp; &quot;quoted&quot;'
    const got = elements.rezygiskd_reason ? elements.rezygiskd_reason.innerHTML : ''
    if (got !== want) fail(`daemon reason: ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`)

    // the daemon runs again: the reason is gone on the next update
    stateJson = JSON.stringify({ root: 'Magisk', monitor: { state: '0' }, rezygiskd: { 64: { state: 1, modules: [] } }, zygote: { 64: 1 } })
    await home.onceViewAfterUpdate()
    await settle()
    if (elements.rezygiskd_reason.innerHTML !== '') fail(`daemon reason after the daemon runs again: ${JSON.stringify(elements.rezygiskd_reason.innerHTML)}`)
    // the page has the element (the stand-in document makes up any id)
    if (!readFileSync(join(root, 'webroot', 'js', 'pages', 'home', 'index.html'), 'utf8').includes('id="rezygiskd_reason"')) fail('home/index.html has no rezygiskd_reason element')
    break
  }
  case 'monitor_reason_shown': {
    // why the monitor stopped (state.json monitor.reason) is shown under its status as text;
    // a button tap changes the state, so it empties the reason read before
    // (the Home page pageLoader opens at start settles first: it reads its own strings)
    await settle()
    currentPage = 'actions'
    const actions = await import(pathToFileURL(join(web, 'js', 'pages', 'actions', 'index.js')))
    stateJson = JSON.stringify({ root: 'Magisk', monitor: { state: '2', reason: 'Zygote crashed <b>' } })
    rejections.length = 0
    await actions.loadOnceView()
    await settle()
    if (rejections.length) fail(`page update failed: ${rejections[0]}`)
    const strings = JSON.parse(readFileSync(join(web, 'lang', 'en_US.json'), 'utf8')).pages.actions
    const status = elements.monitor_status ? elements.monitor_status.innerHTML : ''
    if (status !== strings.monitor.status.stopped) fail(`monitor status: ${JSON.stringify(status)}`)
    const got = elements.monitor_reason ? elements.monitor_reason.innerHTML : ''
    if (got !== 'Zygote crashed &lt;b&gt;') fail(`monitor reason: ${JSON.stringify(got)}, expected ${JSON.stringify('Zygote crashed &lt;b&gt;')}`)

    await actions.load()
    for (const button of ['monitor_start_button', 'monitor_pause_button', 'monitor_stop_button']) {
      elements.monitor_status.innerHTML = strings.monitor.status.stopped
      elements.monitor_reason.innerHTML = 'Zygote crashed &lt;b&gt;'
      for (const fn of (elementHandlers[button] || {}).click || []) fn()
      if (elements.monitor_reason.innerHTML !== '') fail(`monitor reason after a ${button} tap: ${JSON.stringify(elements.monitor_reason.innerHTML)}`)
    }

    // tracing, no reason written: nothing shown
    stateJson = JSON.stringify({ root: 'Magisk', monitor: { state: '0' } })
    elements.monitor_reason.innerHTML = 'stale'
    await actions.onceViewAfterUpdate()
    await settle()
    if (elements.monitor_reason.innerHTML !== '') fail(`monitor reason while tracing: ${JSON.stringify(elements.monitor_reason.innerHTML)}`)
    // the page has the element (the stand-in document makes up any id)
    if (!readFileSync(join(root, 'webroot', 'js', 'pages', 'actions', 'index.html'), 'utf8').includes('id="monitor_reason"')) fail('actions/index.html has no monitor_reason element')
    break
  }
  case 'daemon_reason_readable': {
    // the daemon reason sits on the status card: it takes the card's text colour (lock, as the
    // status beside it), not the --desc grey, which the light theme sets to the card colour
    const html = readFileSync(join(root, 'webroot', 'js', 'pages', 'home', 'index.html'), 'utf8')
    const tag = (html.match(/<div\b[^>]*id="rezygiskd_reason"[^>]*>/) || [''])[0]
    const cls = ((tag.match(/class="([^"]*)"/) || [, ''])[1]).split(/\s+/)
    if (!cls.includes('lock') || cls.includes('desc')) fail(`rezygiskd_reason classes: ${JSON.stringify(cls)} (expected lock, not desc)`)
    break
  }
  case 'monitor_reason_own_line': {
    // the title row spreads its items across the card: the reason under the status, not a third
    // item of that row, where it squeezes title and status until their words break
    const html = readFileSync(join(root, 'webroot', 'js', 'pages', 'actions', 'index.html'), 'utf8')
    const parent = divParent(html, 'monitor_reason')
    if (parent === null || parent.split(/\s+/).includes('liste') || parent !== divParent(html, 'monitor_status')) fail(`monitor_reason in a div of class ${JSON.stringify(parent)}, monitor_status in ${JSON.stringify(divParent(html, 'monitor_status'))}`)
    break
  }
  case 'monitor_ctl_binary': {
    // the monitor buttons reach whichever zygisk-ptrace is installed
    currentPage = 'actions'
    const actions = await import(pathToFileURL(join(web, 'js', 'pages', 'actions', 'index.js')))
    await actions.load()
    const strings = JSON.parse(readFileSync(join(web, 'lang', 'en_US.json'), 'utf8')).pages.actions
    for (const installed of [['32'], ['64', '32']]) {
      const bin = join(scratch, `modules-${installed.join('-')}`, 'rezygisk', 'bin')
      mkdirSync(bin, { recursive: true })
      for (const abi of installed) {
        writeFileSync(join(bin, `zygisk-ptrace${abi}`), `#!/bin/sh\necho "${abi} $*" > "${bin}/ran"\n`, { mode: 0o755 })
      }
      for (const [button, want] of [['monitor_start_button', 'ctl start'], ['monitor_pause_button', 'ctl stop'], ['monitor_stop_button', 'ctl exit']]) {
        element('monitor_status').innerHTML = strings.monitor.status.tracing
        commands.length = 0
        for (const fn of (elementHandlers[button] || {}).click || []) fn()
        const command = commands.find((c) => c.includes('zygisk-ptrace'))
        if (!command) fail(`${button}: no command`)
        writeFileSync(join(bin, 'ran'), '')
        try {
          execFileSync('sh', ['-c', command.replaceAll('/data/adb/modules/', `${dirname(dirname(bin))}/`)])
        } catch (e) {}
        const ran = readFileSync(join(bin, 'ran'), 'utf8').trim()
        if (ran !== `${installed[0]} ${want}`) fail(`${button} with zygisk-ptrace ${installed.join(', ')} installed ran: ${JSON.stringify(ran)} (command: ${command})`)
      }
    }
    break
  }
  case 'system_theme_follows_choice': {
    // the WebUI opens with the "system" theme, then dark is chosen: an OS light/dark
    // switch no longer changes the colors; with "system" chosen again it does
    const store = { '/ReZygisk/theme': 'system' }
    globalThis.localStorage = { getItem: (k) => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = String(v) } }
    let schemeListener = null
    window.matchMedia = () => ({ matches: false, addEventListener: (name, fn) => { schemeListener = fn } })
    const backgrounds = []
    const plainDocument = globalThis.document
    globalThis.document = new Proxy({}, {
      get: (t, p) => (p === 'querySelector' ? () => ({ style: { setProperty: (k, v) => { if (k === '--background') backgrounds.push(v) } } }) : plainDocument[p])
    })
    await import(pathToFileURL(join(web, 'js', 'preloader.js')))
    if (!schemeListener) fail('no prefers-color-scheme listener')
    store['/ReZygisk/theme'] = 'dark'
    backgrounds.length = 0
    schemeListener({ matches: false })
    if (backgrounds.length !== 0) fail(`dark chosen, OS switched to light: colors set to ${JSON.stringify(backgrounds)}`)
    store['/ReZygisk/theme'] = 'system'
    schemeListener({ matches: true })
    if (!backgrounds.includes('#141414')) fail(`system chosen, OS switched to dark: colors ${JSON.stringify(backgrounds)}`)
    break
  }
  case 'settings_reload_listeners_once': {
    // a language pick reloads the settings page: each switch still has one click handler,
    // so one tap flips its setting once (two handlers flip it back)
    currentPage = 'settings'
    const utils = (await import(pathToFileURL(join(web, 'js', 'pages', 'utils.js')))).default
    const settings = await import(pathToFileURL(join(web, 'js', 'pages', 'settings', 'index.js')))
    utils.removeAllListeners()
    await settings.load()
    await pageLoader.reloadPage()
    await settle()
    for (const id of ['rz_webui_fullscreen_switch', 'rz_webui_font_switch', 'lang_page_toggle', 'theme_page_toggle']) {
      const n = ((elementHandlers[id] || {}).click || []).length
      if (n !== 1) fail(`${id}: ${n} click handlers after the reload`)
    }
    break
  }
  case 'amoled_after_light_switch_color': {
    // Light, then Amoled in the same session: every color Light sets is set again by Amoled
    // (the switch track color was left light on the black theme)
    const props = {}
    const root = { style: { setProperty: (name, value) => { props[name] = value } } }
    const pageDocument = globalThis.document
    globalThis.document = new Proxy({}, { get: (t, p) => (p === 'querySelector' ? () => root : pageDocument[p]) })
    const light = await import(pathToFileURL(join(web, 'js', 'themes', 'light.js')) + '?themes')
    const amoled = await import(pathToFileURL(join(web, 'js', 'themes', 'amoled.js')) + '?themes')
    globalThis.document = pageDocument
    light.setLight(false)
    const lightProps = { ...props }
    for (const name of Object.keys(props)) delete props[name]
    amoled.setAmoled(false)
    const left = Object.keys(lightProps).filter((name) => !(name in props))
    if (left.length) fail(`left as Light set them: ${left.map((name) => `${name}=${lightProps[name]}`).join(', ')}`)
    break
  }
  case 'rtl_restored': {
    // Arabic chosen in an earlier session: the page opens right to left
    const store = { '/TreatWheel/language': 'ar_EG' }
    globalThis.localStorage = { getItem: (k) => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = String(v) } }
    const attrs = {}
    const plainDocument = globalThis.document
    globalThis.document = new Proxy({}, {
      get: (t, p) => (p === 'getElementById' ? (id) => (id === 'main_html' ? { setAttribute: (k, v) => { attrs[k] = v } } : plainDocument.getElementById(id)) : plainDocument[p])
    })
    await import(pathToFileURL(join(web, 'js', 'preloader.js')))
    if (attrs.dir !== 'rtl') fail(`dir after opening with ar_EG: ${JSON.stringify(attrs.dir)}`)
    break
  }
  case 'actions_listeners_once': {
    // leaving the page drops its listeners (utils.removeAllListeners, as pageLoader does):
    // after three visits one tap runs one command
    currentPage = 'actions'
    const actions = await import(pathToFileURL(join(web, 'js', 'pages', 'actions', 'index.js')))
    const utils = (await import(pathToFileURL(join(web, 'js', 'pages', 'utils.js')))).default
    const strings = JSON.parse(readFileSync(join(web, 'lang', 'en_US.json'), 'utf8')).pages.actions
    for (let visit = 0; visit < 3; visit++) {
      if (visit > 0) utils.removeAllListeners()
      await actions.load()
    }
    for (const button of ['monitor_start_button', 'monitor_pause_button', 'monitor_stop_button']) {
      element('monitor_status').innerHTML = strings.monitor.status.tracing
      commands.length = 0
      for (const fn of [...((elementHandlers[button] || {}).click || [])]) fn()
      const sent = commands.filter((c) => c.includes('zygisk-ptrace')).length
      if (sent !== 1) fail(`${button}: ${sent} commands for one tap after three visits`)
    }
    break
  }
  case 'language_tap_reloads_settings_only': {
    // the card listener cut from the real language minipage: a tap while the minipage still slides
    // in (loadPage refused by its running transition, the minipage still the current page) leaves
    // it as it is; a tap while it slides out (Settings already current, loadPage refused as the
    // same page) and a normal tap reload Settings once
    const src = readFileSync(join(web, 'js', 'pages', 'settings', 'minipage', 'language', 'index.js'), 'utf8')
    const a = src.indexOf('export async function load()')
    if (a === -1) fail('load not found in the language minipage')
    const make = new Function('document', 'setLanguage', 'loadPage', 'reloadPage', 'whichCurrentPage',
      `${src.slice(a).replace('export async function load()', 'async function load()')}\nreturn load`)
    const run = async (start, loadPageResult) => {
      let current = start
      let clicks = []
      const reloads = []
      const doc = {
        addEventListener: (name, fn) => { if (name === 'click') clicks.push(fn) },
        removeEventListener: (name, fn) => { clicks = clicks.filter((f) => f !== fn) },
        getElementById: () => ({ setAttribute: () => {} })
      }
      const loadPage = async (pageId) => {
        if (loadPageResult) current = pageId
        return loadPageResult
      }
      const load = make(doc, () => {}, loadPage, () => { reloads.push(current) }, () => current)
      await load()
      for (const fn of [...clicks]) await fn({ target: { getAttribute: (k) => (k === 'lang-data' ? 'de_DE.json' : null) } })
      return JSON.stringify(reloads)
    }
    const entry = await run('mini_settings_language', false)
    const leaving = await run('settings', false)
    const normal = await run('mini_settings_language', true)
    if (entry !== '[]' || leaving !== '["settings"]' || normal !== '["settings"]') {
      fail(`pages reloaded: during the entry ${entry} (want []), while leaving ${leaving}, normal ${normal} (want ["settings"])`)
    }
    break
  }
  case 'language_list_cards': {
    // ls ends its list with a newline, and one file cannot be parsed: one card per readable language
    writeFileSync(join(web, 'lang', 'broken.json'), '{ not json')
    langListStdout = 'en_US.json\nbroken.json\n'
    const lang = await import(pathToFileURL(join(web, 'js', 'pages', 'settings', 'minipage', 'language', 'index.js')))
    await lang.loadOnce()
    await lang.loadOnceView()
    const html = elements.lang_list ? elements.lang_list.innerHTML : ''
    const shown = [...html.matchAll(/font-size: 1\.1em;">([^<]*)</g)].map((m) => m[1])
    const want = [JSON.parse(readFileSync(join(web, 'lang', 'en_US.json'), 'utf8')).langName]
    if (JSON.stringify(shown) !== JSON.stringify(want)) fail(`cards:    ${JSON.stringify(shown)}\nexpected: ${JSON.stringify(want)}`)
    break
  }
  case 'language_list_empty': {
    // an empty language dir is reported and shows no card
    langListStdout = ''
    const lang = await import(pathToFileURL(join(web, 'js', 'pages', 'settings', 'minipage', 'language', 'index.js')))
    await lang.loadOnce()
    await lang.loadOnceView()
    const html = elements.lang_list ? elements.lang_list.innerHTML : ''
    if (!toasts.includes('No languages found!') || html.includes('font-size')) fail(`toasts: ${JSON.stringify(toasts)}\nlang_list: ${html}`)
    break
  }
  case 'modules_state_unreadable': {
    failing = 'state.json'
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    rejections.length = 0
    await modules.loadOnceView()
    await settle()
    if (rejections.length) fail(`page update failed: ${rejections[0]}`)
    break
  }
  case 'modules_names_unreadable': {
    stateJson = JSON.stringify({ rezygiskd: { 64: { modules: ['example_module'] } } })
    failing = 'module.prop'
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    rejections.length = 0
    await modules.loadOnceView()
    await settle()
    if (rejections.length) fail(`page update failed: ${rejections[0]}`)
    const html = elements.modules_list ? elements.modules_list.innerHTML : ''
    if (!html.includes('example_module')) fail(`modules_list without the module: ${html}`)
    break
  }
  case 'credit_link_quoted': {
    await import(pathToFileURL(join(web, 'js', 'preloader.js')))
    await settle()
    commands.length = 0
    const link = `github.com/example'; touch ${scratch}/pwned; echo '`
    for (const fn of documentHandlers.click || []) await fn({ target: { getAttribute: () => link } })
    await settle()

    const want = `am start -a android.intent.action.VIEW -d 'https://${link.replace(/'/g, "'\\''")}'`
    const command = commands.find((c) => c.startsWith('am start'))
    if (command !== want) fail(`command:  ${command}\nexpected: ${want}`)
    break
  }
  case 'credit_link_exec_throws': {
    // exec of am start fails outright: the address is shown once, without an error. The WebView
    // must not open it: every page in it has ksu, a root shell
    await import(pathToFileURL(join(web, 'js', 'preloader.js')))
    await settle()
    const plainExec = ksu.exec
    ksu.exec = (command, options, callback) => {
      if (command.startsWith('am start')) throw new Error('exec unavailable')
      return plainExec(command, options, callback)
    }
    const opened = []
    window.open = (url) => { opened.push(url); return {} }
    toasts.length = 0
    for (const fn of documentHandlers.click || []) await fn({ target: { getAttribute: () => 'github.com/example' } })
    await settle()
    if (opened.length !== 0) fail(`the WebView opened ${JSON.stringify(opened)}`)
    if (JSON.stringify(toasts) !== '["https://github.com/example"]') fail(`toasts: ${JSON.stringify(toasts)}`)
    break
  }
  case 'credit_link_without_ksu': {
    // no ksu (the WebUI opened in a desktop browser): exec answers from the development
    // stand-ins as a promise, so the credit link handler's .catch works and the link opens
    await import(pathToFileURL(join(web, 'js', 'preloader.js')))
    await settle()
    delete globalThis.ksu
    const opened = []
    window.open = (url) => { opened.push(url); return {} }
    try {
      for (const fn of documentHandlers.click || []) await fn({ target: { getAttribute: () => 'github.com/example' } })
    } catch (e) {
      fail(`click handler threw: ${e}`)
    }
    await settle()
    if (opened.length !== 1) fail(`link opened ${opened.length} times: ${JSON.stringify(opened)}`)
    break
  }
  case 'dev_stand_ins_current': {
    // the desktop stand-in answers match what the pages run today, taken from the pages
    // themselves: the language list is the shipped lang dir, and the modules page's name
    // command gets one N: line per module
    const { getDevelopmentExecResponse } = await import(pathToFileURL(join(web, 'js', 'development_kit.js')))
    stateJson = JSON.stringify({ rezygiskd: { 64: { modules: ['example_module'] } } })
    langListStdout = 'en_US.json\n'
    const modules = await import(pathToFileURL(join(web, 'js', 'pages', 'modules', 'index.js')))
    const lang = await import(pathToFileURL(join(web, 'js', 'pages', 'settings', 'minipage', 'language', 'index.js')))
    commands.length = 0
    await modules.loadOnceView()
    await lang.loadOnce()
    await settle()
    const langCommand = commands.find((c) => c.includes('webroot/lang'))
    const namesCommand = commands.find((c) => c.includes('module.prop'))
    if (!langCommand || !namesCommand) fail(`page commands not seen: ${JSON.stringify(commands)}`)
    const langList = getDevelopmentExecResponse(langCommand)
    const listed = langList.stdout.split('\n').sort()
    const shipped = readdirSync(join(web, 'lang')).sort()
    if (langList.errno !== 0 || JSON.stringify(listed) !== JSON.stringify(shipped)) fail(`stand-in lang list for ${langCommand}: ${JSON.stringify(langList)}, shipped ${JSON.stringify(shipped)}`)
    const names = getDevelopmentExecResponse(namesCommand)
    if (names.errno !== 0 || !names.stdout.split('\n').some((l) => l.startsWith('N:'))) fail(`stand-in module names for ${namesCommand}: ${JSON.stringify(names)}`)
    break
  }
  case 'error_log_exec_throws': {
    // exec of the log command fails outright: the error and rejection handlers leave no
    // rejection of their own (each would fire the rejection handler again, without end)
    await settle()
    rejections.length = 0
    const plainExec = ksu.exec
    let logCalls = 0
    ksu.exec = (command, options, callback) => {
      if (command.includes('webui_error.log')) { logCalls++; throw new Error('exec unavailable') }
      return plainExec(command, options, callback)
    }
    for (const fn of handlers.error || []) fn({ message: 'example error', error: null })
    for (const fn of handlers.unhandledrejection || []) fn({ reason: 'example reason' })
    await settle()
    if (logCalls !== 2 || rejections.length !== 0) fail(`log commands ${logCalls}, rejections left unhandled ${rejections.length}`)
    break
  }
  case 'language_switch_retranslates': {
    // solveStrings, hotReloadStrings and getStrings cut from the real pageLoader.js run on every
    // shipped template: a page shown in language A and re-translated to B reads as the same
    // template shown in B, for every pair of shipped languages; on Actions also with the status
    // text the page wrote ("Stopped"), and on Settings after the page was solved twice (reloadPage)
    const src = readFileSync(join(web, 'js', 'pages', 'pageLoader.js'), 'utf8')
    const cut = (from, to) => {
      const a = src.indexOf(from)
      const b = src.indexOf(to, a)
      if (a === -1 || b === -1) fail(`${from} not found in pageLoader.js`)
      return src.slice(a, b)
    }
    const code = cut('async function hotReloadStrings', '\nasync function getPageScripts') +
      cut('export function getStrings', '\nexport function setLanguage').replace('export function', 'function')
    let lang = 'en_US'
    const pageReplacements = {}
    const make = new Function('pageReplacements', 'localStorage', 'toast', 'document', 'allMainPages', 'allPages', 'moduleName', 'fetch',
      `${code}\nreturn { hotReloadStrings, solveStrings, getStrings }`)
    const pages = ['home', 'modules', 'actions', 'settings', 'mini_settings_language', 'mini_settings_theme']
    const f = make(pageReplacements, { getItem: () => lang }, () => {},
      { getElementById: () => ({}) }, ['home', 'modules', 'actions', 'settings'], pages, 'TreatWheel', globalThis.fetch)
    const templates = {}
    for (const p of pages) {
      const m = /^mini_(.*)_(.*)$/.exec(p)
      templates[p] = readFileSync(join(web, 'js', 'pages', ...(m ? [m[1], 'minipage', m[2]] : [p]), 'index.html'), 'utf8')
    }
    const langs = readdirSync(join(web, 'lang')).filter((n) => n.endsWith('.json')).map((n) => n.slice(0, -5)).sort()
    const solve = async (p, l) => { lang = l; pageReplacements[p] = []; return f.solveStrings(templates[p], p) }
    const hot = async (html, p, l) => { lang = l; return f.hotReloadStrings(html, p) }
    const wrong = []
    for (const a of langs) {
      for (const b of langs) {
        if (a === b) continue
        for (const p of pages) {
          const want = await solve(p, b)
          let html = await solve(p, a)
          if (p === 'settings') {
            // reloadPage solved the page again (in A) without clearing its list
            lang = a
            html = await f.solveStrings(templates[p], p)
          }
          if (p === 'actions') {
            // the page wrote the monitor status: the Unknown slot now holds A's "Stopped" text
            const sa = JSON.parse(readFileSync(join(web, 'lang', `${a}.json`), 'utf8')).pages.actions.monitor.status
            const sb = JSON.parse(readFileSync(join(web, 'lang', `${b}.json`), 'utf8')).pages.actions.monitor.status
            const slotA = `id="monitor_status" class="dimc" style="font-size: 1.1em;">${sa.unknown}<`
            const slotB = `id="monitor_status" class="dimc" style="font-size: 1.1em;">${sb.unknown}<`
            // the status slot must be found as written here, or this variant would compare plain re-translations
            if (!html.includes(slotA) || !want.includes(slotB)) fail(`${a} -> ${b} actions: the monitor status slot is not in the page as the test writes it`)
            html = html.replace(slotA, `id="monitor_status" class="dimc" style="font-size: 1.1em;">${sa.stopped}<`)
            const got = await hot(html, p, b)
            const expect = want.replace(slotB, `id="monitor_status" class="dimc" style="font-size: 1.1em;">${sa.stopped}<`)
            if (got !== expect) wrong.push(`${a} -> ${b} ${p} (status written by the page)`)
            continue
          }
          const got = await hot(html, p, b)
          if (got !== want) wrong.push(`${a} -> ${b} ${p}`)
        }
      }
    }
    if (wrong.length) fail(`${wrong.length} wrong re-translations, first: ${wrong.slice(0, 6).join('; ')}`)
    break
  }
  default:
    process.exit(2)
}

process.exit(0)
