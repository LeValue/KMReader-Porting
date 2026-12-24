"""Check input capture across chapters and pointer alignment during paging."""
import json
import sys
from playwright.sync_api import sync_playwright

url, config = sys.argv[1], json.loads(sys.argv[2])
with sync_playwright() as pw:
    browser = pw.chromium.launch(headless=True, args=['--no-sandbox'])
    if config['direction'] == 'ltr':
        page = browser.new_page(viewport={'width':394,'height':844},has_touch=True,is_mobile=True,device_scale_factor=3)
        page.set_default_timeout(10000)
        page.goto(url)
        page.evaluate('(c)=>reader.open(c)',config)
        touch=page.context.new_cdp_session(page)
        for iteration in range(3):
            page.evaluate('reader.display("two.xhtml")')
            for start,end in [(6,240),(388,135)]:
                saved=page.evaluate('reader.position().start.cfi')
                page.evaluate('()=>{window.inputChapter=document.querySelector("#viewer iframe");}')
                touch.send('Input.dispatchTouchEvent',{'type':'touchStart','touchPoints':[{'x':start,'y':422}]})
                for step in range(1,9):
                    touch.send('Input.dispatchTouchEvent',{'type':'touchMove','touchPoints':[{'x':start+(end-start)*step/8,'y':422}]})
                page.wait_for_function('()=>!!document.getElementById("page-gesture")')
                assert page.evaluate('inputChapter.isConnected'), 'Preview destroyed the touch input document'
                assert page.evaluate('reader.position().start.cfi')==saved, 'Chapter committed before touch release'
                touch.send('Input.dispatchTouchEvent',{'type':'touchEnd','touchPoints':[]})
                page.wait_for_function('()=>!document.getElementById("page-gesture")')
                assert page.evaluate('reader.position().start.cfi')!=saved, 'Released chapter turn did not commit'
            page.evaluate('reader.previous()')
            page.evaluate('reader.next()')
        page.evaluate('reader.destroy()')
        page.close()
    width = 1200
    desktop = browser.new_page(viewport={'width': width, 'height': 720}, device_scale_factor=1.25)
    desktop.set_default_timeout(10000)
    desktop.goto(url)
    direction = config['direction']
    desktop_config = {**config,
                      'preferences': {**config['preferences'], 'columns': 2}}
    desktop.evaluate('(c)=>reader.open(c)', desktop_config)
    desktop.evaluate('''() => {
        const start = KMReaderSheetEffect.prototype.start;
        KMReaderSheetEffect.prototype.start = function(...args) {
            window.mouseEffect = this;
            return start.apply(this, args);
        };
    }''')
    for style in ['slide', 'cover']:
        desktop.evaluate('(p)=>reader.preferences(p)', {**desktop_config['preferences'], 'transition': style})
        for delta in [1, -1]:
            desktop.evaluate('reader.display("two.xhtml")')
            saved = desktop.evaluate('reader.position().start.cfi')
            physical = delta if direction == 'ltr' else -delta
            start = width - 6 if physical > 0 else 6
            desktop.mouse.move(start, 5)
            desktop.mouse.down()
            for distance in [45, 130, 440]:
                desktop.mouse.move(start - physical * distance, 5)
                desktop.wait_for_function('''([style, physical, distance]) => {
                    const layer = document.querySelector('[data-page-motion-preview]');
                    if (!layer) return false;
                    const [before, after] = layer.children;
                    const offset = image => new DOMMatrix(getComputedStyle(image).transform).m41;
                    const oldOnTop = style === 'slide' && !mouseEffect.reverse;
                    const oldRate = oldOnTop ? 1 : style === 'slide' ? .1 : 0;
                    const newRate = oldOnTop ? .1 : 1;
                    const remaining = after.getBoundingClientRect().width - distance;
                    return Math.abs(offset(before) + physical * distance * oldRate) < 1 &&
                      Math.abs(offset(after) - physical * remaining * newRate) < 1;
                }''', arg=[style, physical, distance])
                assert desktop.evaluate('mouseEffect.spread'), (style, direction, delta)
                assert desktop.evaluate('reader.position().start.cfi') == saved
            desktop.mouse.up()
            desktop.wait_for_function('()=>!document.getElementById("page-gesture")')
            assert desktop.evaluate('reader.position().start.cfi') != saved, (style, direction, delta)
    desktop.evaluate('reader.destroy()')
    browser.close()
print('Touch chapter crossings and one-to-one mouse motion in both directions passed')
