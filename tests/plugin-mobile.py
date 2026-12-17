"""Offline touch checks. Use bundled setup assets and MCP sources, never a live host."""
from pathlib import Path
from urllib.parse import urlsplit

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'paseo/runtime'
MCP = ROOT / 'mcp-runtime/ha/vendor/packages/mcp-admin-ui/src'
ORIGIN = 'https://od.invalid'
HEAD = ('<link rel="stylesheet" href="/_woow/od-plugins.css">'
        '<script defer src="/_woow/od-plugins.js"></script></head>')
TERMINAL = """<!doctype html><head><style>html,body,#terminal-container{height:100%;width:100%}</style></head>
<body><div id="terminal-container"><div id="xterm"></div></div><script>
window.term = { element: document.querySelector('#xterm'), buffer: {active: {cursorX: 1}},
  onWriteParsed() {}, onSelectionChange() {}, hasSelection() {return false} };
</script></body>"""
SETTINGS = """<!doctype html><head><meta name="viewport" content="width=device-width, initial-scale=1">
<style>body{margin:0} .settings-page-surface{display:grid} section{display:flex;flex-direction:column}</style>
</head><body><div class="settings-page-shell"><div class="settings-page-surface">
<aside id="settings-sidebar"><button data-testid="settings-nav-omnigent" class="active">Omnigent</button>
<button class="settings-nav-item">Other settings</button></aside><main class="settings-content">
<section data-testid="omnigent-integration-section"><h3>Omnigent</h3>
<select><option>Very long workspace name for testing on narrow screens</option></select>
<button>Connect</button></section></main></div></div></body>"""
PAGES = {
    '/console/': TERMINAL,
    '/settings/omnigent': SETTINGS,
    '/paseo/setup/': (RUNTIME / 'ui/setup.html').read_text(),
    '/mcp-admin/access': (MCP / 'index.html').read_text().replace('__MCP_UI_BASE__', '/mcp-admin'),
}
ASSETS = {f'/_woow/od-plugins.{ext}': (ROOT / f'config/od-plugins.{ext}').read_text()
          for ext in ('js', 'css')}
for ext in ('js', 'css'):
    ASSETS[f'/paseo/assets/setup.{ext}'] = (RUNTIME / f'ui/setup.{ext}').read_text()
# Exercise the real ES modules without installing Vite or downloading fonts.
for name in ('api.js', 'contracts.js', 'app.js'):
    ASSETS['/mcp-admin/assets/' + name] = (MCP / name).read_text().replace("import './styles.css';", '')
ASSETS['/mcp-admin/assets/app.css'] = ':root' + (MCP / 'styles.css').read_text().split(':root', 1)[1]
configured = False
posts = []
errors = []


def intercept(route):
    req = route.request
    path = urlsplit(req.url).path
    if not req.url.startswith(ORIGIN + '/'):
        errors.append('unexpected external request')
        return route.abort()
    # The standalone screens reference the host's existing font and agent icons.
    if path in ('/fonts/AlbertSans-VariableFont_wght.ttf', '/agent-icons/claude.svg',
                '/agent-icons/codex.svg', '/agent-icons/pi.svg'):
        return route.fulfill(status=404, body='')
    if path in PAGES:
        return route.fulfill(content_type='text/html; charset=utf-8', body=PAGES[path].replace('</head>', HEAD))
    if path in ASSETS:
        mime = 'text/css' if path.endswith('.css') else 'text/javascript'
        return route.fulfill(content_type=mime + '; charset=utf-8', body=ASSETS[path])
    if path == '/mcp-admin/api/bootstrap':
        return route.fulfill(json={'base_path': '/mcp-admin', 'api_base': '/mcp-admin/api', 'product': 'opendesign'})
    if req.url == ORIGIN + '/api/paseo-bridge':
        if req.method == 'GET':
            return route.fulfill(json={'schemaVersion': 1, 'phase': 'stopped', 'daemon': {'reachable': False},
                                       'providers': [{'provider': p, 'authentication': 'login_required'}
                                                     for p in ('claude', 'codex')]})
        if req.method == 'POST':
            data = req.post_data_json
            provider = data.get('provider')
            posts.append((data.get('action'), provider, data.get('step'), data.get('confirmReauth')))
            if data.get('step') == 'cancel':
                return route.fulfill(json={'provider': provider, 'state': 'cancelled'})
            if configured and not data.get('confirmReauth'):
                return route.fulfill(json={'provider': provider, 'state': 'credential_present'})
            dto = {'provider': provider, 'state': 'pending'}
            if provider == 'claude':
                dto.update(requiresCode=True, authorizationUrl='https://claude.ai/')
            else:
                dto.update(deviceCode='EXAMPLE-ONLY', authorizationUrl='https://auth.openai.com/')
            return route.fulfill(json=dto)
    errors.append('unexpected request')
    route.abort()


def fits(page):
    assert page.evaluate('document.documentElement.scrollWidth <= innerWidth'), 'page overflows horizontally'


def touch_size(node):
    box = node.bounding_box()
    assert box and min(box['width'], box['height']) >= 44, 'touch target smaller than 44px'


def login(page, provider):
    badge = page.locator('#provider-' + provider)
    expect(badge).to_have_attribute('data-od-account', 'login')
    posts.clear()
    button = page.locator('#login-' + provider)
    touch_size(button)
    button.tap()
    panel = page.locator('#login-panel')
    expect(panel).to_be_visible()
    panel.evaluate('e => e.scrollIntoView({block:"center"})')
    assert page.locator('main').bounding_box()['y'] == 130, 'sign-in must scroll inside Settings'
    assert posts == [('login', provider, 'start', None)], 'wrong or duplicate sign-in request'
    expect(page.locator('#provider')).to_have_value(provider)
    expect(page.locator('#login-link')).to_be_visible()
    expect(page.locator('#login-link')).to_have_attribute('rel', 'noopener noreferrer')
    expect(page.locator('#login-link')).to_have_attribute('referrerpolicy', 'no-referrer')
    expect(page.locator('#login-claude')).to_be_disabled()
    expect(page.locator('#login-codex')).to_be_disabled()
    if provider == 'claude':
        expect(page.locator('#login-code')).to_be_hidden()
        expect(page.locator('#login-copy')).to_be_hidden()
        expect(page.locator('#login-code-input')).to_be_visible()
        expect(page.locator('#login-code-input')).to_have_css('background-color', 'rgb(240, 240, 240)')
        expect(page.locator('#login-code-input')).to_have_css('font-size', '16px')
    else:
        expect(page.locator('#login-code-input')).to_be_hidden()
        touch_size(page.locator('#login-copy'))
        page.tap('#login-copy')
        expect(page.locator('#copy-feedback')).to_have_text('已複製')
    fits(page)
    page.tap('#login-close')
    expect(page.locator('#login-panel')).to_be_hidden()
    assert page.locator('#login-link').get_attribute('href') is None
    assert not page.locator('#login-code').text_content()


def reauth(page):
    global configured
    configured = True
    posts.clear()
    page.tap('#login-codex')
    expect(page.locator('#login-reauth')).to_be_visible()
    expect(page.locator('#login-link')).to_be_hidden()
    assert posts == [('login', 'codex', 'start', None)]
    page.tap('#login-reauth')
    expect(page.locator('#login-copy')).to_be_visible()
    assert posts[-1] == ('login', 'codex', 'start', True)
    page.tap('#login-cancel')
    expect(page.locator('#login-copy')).to_be_hidden()
    assert posts[-1] == ('login', 'codex', 'cancel', None)
    configured = False


def check(page, path):
    page.goto(ORIGIN + path)
    menu = page.locator('#od-plugin-menu')
    expect(menu).to_be_visible()
    assert page.evaluate('innerWidth') == page.viewport_size['width']
    touch_size(menu)
    fits(page)
    menu.tap()
    nav = page.locator('#od-plugin-nav')
    expect(nav.locator('[aria-current=page]')).to_have_count(1)
    for key in ('terminal', 'mcp', 'paseo', 'omnigent'):
        touch_size(nav.locator(f'[data-od-target="{key}"]'))
    nav.locator('[aria-current=page]').tap()
    expect(menu).to_have_attribute('aria-expanded', 'false')
    if path == '/paseo/setup/':
        for provider in ('claude', 'codex'):
            login(page, provider)
        reauth(page)
    if path == '/console/':
        tools = page.locator('#od-terminal-tools')
        expect(tools.locator('button')).to_have_count(3)
        page.evaluate('() => { document.documentElement.requestFullscreen = async () => { throw new Error("embedded") } }')
        tools.get_by_role('button', name='全螢幕', exact=True).tap()
        expect(menu).to_be_hidden()
        tools.get_by_role('button', name='退出全螢幕', exact=True).tap()
        expect(menu).to_be_visible()
        assert page.locator('#terminal-container').evaluate('e => e.getBoundingClientRect().bottom <= innerHeight')
    if path == '/mcp-admin/access':
        expect(page.locator('.shell nav a')).to_have_count(4)
        assert len(set(page.locator('.shell nav a').evaluate_all('(links) => links.map(a => a.offsetTop)'))) == 1
        for link in page.locator('.shell nav a').all():
            touch_size(link)
    if path == '/settings/omnigent':
        touch_size(page.locator('.settings-content button'))
        page.locator('[data-testid=settings-nav-omnigent]').evaluate("e => e.classList.remove('active')")
        expect(menu).to_have_count(0)


with sync_playwright() as playwright:
    expect.set_options(timeout=1500)
    browser = playwright.chromium.launch()
    try:
        page = browser.new_page(is_mobile=True, has_touch=True, locale='zh-TW', service_workers='block')
        page.add_init_script('''Object.defineProperty(navigator, "clipboard", {
          value: {writeText: async () => {}}
        });''')
        page.route('**/*', intercept)
        page.on('pageerror', lambda _: errors.append('page script failed'))
        for width, height in ((320, 640), (390, 844), (844, 390)):
            page.set_viewport_size({'width': width, 'height': height})
            for path in PAGES:
                check(page, path)
                assert not errors, errors[0]
                print('ok', width, height, path)
    finally:
        browser.close()
