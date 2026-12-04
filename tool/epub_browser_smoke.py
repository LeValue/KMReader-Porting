"""Exercise the shipped reader scripts against a real Chromium layout engine."""
import json
import sys
import time
from playwright.sync_api import sync_playwright

url, config = sys.argv[1], json.loads(sys.argv[2])
with sync_playwright() as playwright:
    browser = playwright.chromium.launch(headless=True, args=['--no-sandbox'])
    page = browser.new_page(viewport={'width': 420, 'height': 700})
    def wait_for_chapter(name):
        deadline = time.monotonic() + 10
        while not page.evaluate('(name)=>window.reader.position().start.href.endsWith(name)', name):
            if time.monotonic() >= deadline:
                raise AssertionError({'expectedChapter': name, 'position': page.evaluate('window.reader.position()'), 'failures': failures})
            page.wait_for_timeout(100)
    failures = []
    page.on('pageerror', lambda error: failures.append(str(error)))
    page.add_init_script("window.readerMessages=[]; addEventListener('readerEvent', event=>readerMessages.push(event.detail));")
    page.goto(url)
    page.evaluate('(config)=>window.reader.open(config)', config)
    page.wait_for_function("readerMessages.some(m=>m.type==='ready')")
    first = page.evaluate("readerMessages.filter(m=>m.type==='position').at(-1)")
    assert first['pages'] > 1, first
    assert first['changed'] is False
    early_search = page.evaluate('''async () => {
        const view = document.querySelector('#viewer iframe').contentWindow;
        const read = view.Range.prototype.getClientRects;
        const before = reader.position().start.cfi;
        let geometryReads = 0;
        view.Range.prototype.getClientRects = function () {
            geometryReads++;
            return read.call(this);
        };
        try {
            reader.setReaderPanelOpen(true);
            const matches = await reader.search('contains enough text');
            const chapterMatches = view.CSS.highlights.get('kmreader-search').size;
            return {geometryReads, chapterMatches, results: matches.length,
                samePage: reader.position().start.cfi === before,
                visible: readerMessages.some(m => m.type === 'searchVisible')};
        } finally {
            view.Range.prototype.getClientRects = read;
            reader.clearSearch();
            reader.setReaderPanelOpen(false);
        }
    }''')
    assert early_search['chapterMatches'] > 50 and early_search['results'] > 50, early_search
    assert early_search['visible'] and early_search['samePage'], early_search
    assert early_search['geometryReads'] == 1, early_search
    print(json.dumps({'visible_search': early_search}))
    # Inspect the publication iframe, not just the preferences JSON.
    def publication_style():
        return page.evaluate("""() => {
            const doc = document.querySelector('.epub-container iframe').contentDocument;
            const body = doc.defaultView.getComputedStyle(doc.body);
            return {weight:body.fontWeight, size:body.fontSize, background:body.backgroundColor,
                color:body.color, letterSpacing:body.letterSpacing,
                rules:doc.querySelector('#kmreader-preferences').textContent};
        }""")
    themed = {**config['preferences'], 'fontWeight': 700, 'fontSize': 26,
              'advancedLayout': True, 'letterSpacing': .1,
              'backgroundColor': '#132435', 'textColor': '#abcdef'}
    page.evaluate('(value)=>window.reader.preferences(value)', themed)
    css = publication_style()
    assert css['weight'] == '700' and css['size'] == '26px', css
    assert css['background'] == 'rgb(19, 36, 53)' and css['color'] == 'rgb(171, 205, 239)', css
    assert abs(float(css['letterSpacing'].removesuffix('px')) - 2.6) < .01, css
    page.evaluate('(value)=>window.reader.preferences(value)', {**themed, 'advancedLayout': False, 'fontWeight': 0})
    css = publication_style()
    assert 'font-size:' not in css['rules'] and 'letter-spacing:' not in css['rules'] and 'font-weight:' not in css['rules'], css
    assert css['size'] != '26px', css
    page.evaluate('(value)=>window.reader.preferences(value)', config['preferences'])
    assert not page.evaluate("readerMessages.some(m=>m.type==='position' && m.changed)")
    first = page.evaluate("readerMessages.filter(m=>m.type==='position').at(-1)")
    report_index = page.evaluate('readerMessages.length')
    page.set_viewport_size({'width': 421, 'height': 699})
    page.evaluate('window.reader.next()')
    page.evaluate('reader.whenIdle()')
    changed = page.evaluate("index=>readerMessages.slice(index).filter(m=>m.type==='position'&&m.changed)", report_index)
    assert len(changed) == 1, changed
    second = changed[0]
    assert page.evaluate('reader.position().start.cfi') == second['cfi']
    assert second['cfi'] != first['cfi'] and second['changed'] is True, second
    assert second['progression'] > first['progression'], (first, second)
    import base64
    snapshot = 'data:image/png;base64,' + base64.b64encode(page.screenshot()).decode()
    for style in ['slide', 'cover', 'curl']:
        page.evaluate('(value)=>window.reader.turn(value)', {'delta': 1, 'style': style, 'snapshot': snapshot})
        assert not page.evaluate("Boolean(document.querySelector('#page-transition'))")
    page.evaluate('readerMessages.length=0')
    preferences = {**config['preferences'], 'fontSize': 28, 'columns': 1}
    page.evaluate('(value)=>window.reader.preferences(value)', preferences)
    assert not page.evaluate("readerMessages.some(m=>m.type==='position' && m.changed)")
    page.set_viewport_size({'width': 1100, 'height': 650})
    page.wait_for_timeout(400)
    page.evaluate('(value)=>window.reader.preferences(value)', {**preferences, 'columns': 2})
    before_search = page.evaluate('reader.position().start.cfi')
    assert page.evaluate('reader.setReaderPanelOpen(true)')
    matches = page.evaluate("window.reader.search('Paragraph 40')")
    assert matches and matches[0]['cfi'].startswith('epubcfi('), matches
    assert page.evaluate('reader.position().start.cfi') == before_search
    page.evaluate('hit=>window.reader.jumpToSearchResult(hit)', matches[0])
    searched = page.evaluate("readerMessages.filter(m=>m.type==='position').at(-1)")
    assert searched['changed'] is True
    highlight_count = "document.querySelector('#viewer iframe').contentWindow.CSS.highlights.get('kmreader-search')?.size || 0"
    assert page.evaluate(highlight_count) == 1
    page.evaluate('readerMessages.length=0')
    assert page.evaluate('hit=>reader.jumpToSearchResult(hit)', matches[0]) is False
    assert len(page.evaluate("reader.search('Paragraph 40')")) >= 2
    assert page.evaluate("readerMessages.some(event=>event.type==='searchVisible')")
    await_term = "window.reader.search('Paragraph 40 contains enough text')"
    assert page.evaluate(await_term)
    page.evaluate('reader.clearSearch()')
    assert page.evaluate(highlight_count) == 0
    assert page.evaluate('reader.setReaderPanelOpen(false)')
    assert page.evaluate('reader.position().start.cfi') == searched['cfi']
    page.evaluate('(value)=>window.reader.preferences(value)', {**preferences, 'flow': 'scrolled'})
    page.evaluate('readerMessages.length=0')
    page.mouse.move(250, 250)
    page.mouse.wheel(0, 700)
    page.wait_for_timeout(1000)
    scrolled = page.evaluate("readerMessages.filter(m=>m.type==='position').at(-1)")
    assert scrolled and scrolled['changed'] is True and scrolled['progression'] > searched['progression'], scrolled
    end_matches = page.evaluate("window.reader.search('Paragraph 119')")
    first_chapter_end = next(match for match in end_matches if match['href'].endswith('one.xhtml'))
    page.evaluate('(cfi)=>window.reader.display(cfi)', first_chapter_end['cfi'])
    page.mouse.wheel(0, 1200)
    wait_for_chapter('two.xhtml')
    page.wait_for_timeout(300)
    crossed = page.evaluate("readerMessages.filter(m=>m.type==='position' && m.changed).at(-1)")
    assert crossed['href'].endswith('two.xhtml') and crossed['changed'] is True, crossed
    page.mouse.wheel(0, -1200)
    wait_for_chapter('one.xhtml')
    page.wait_for_timeout(300)
    page.evaluate('readerMessages.length=0')
    page.evaluate('(value)=>window.reader.preferences(value)', {**preferences, 'flow': 'scrolled', 'fontSize': 24})
    assert not page.evaluate("readerMessages.some(m=>m.type==='position' && m.changed)")
    for _ in range(2):
        page.evaluate('(value)=>window.reader.preferences(value)', {**preferences, 'flow': 'paged'})
        assert page.evaluate("window.reader.position().start.href.endsWith('one.xhtml')")
        page.evaluate('(value)=>window.reader.preferences(value)', {**preferences, 'flow': 'scrolled'})
    assert not page.evaluate("readerMessages.some(m=>m.type==='position' && m.changed)")
    page.evaluate('(url)=>window.reader.openAuxiliary(url)', config['footnote'])
    assert page.evaluate("document.querySelector('#auxiliary').contentDocument.querySelector('#note').textContent") == 'Supplementary note'
    page.evaluate('window.reader.closeAuxiliary()')
    assert not page.evaluate("Boolean(document.querySelector('#auxiliary'))")
    page.evaluate('window.reader.destroy()')
    page.wait_for_timeout(350)
    page.reload()
    resume = {**config, 'preferences': {**preferences, 'flow': 'scrolled'}, 'cfi': crossed['cfi'], 'href': crossed['href']}
    page.evaluate('(value)=>window.reader.open(value)', resume)
    restored = page.evaluate("readerMessages.filter(m=>m.type==='position').at(-1)")
    assert restored['href'].endswith('two.xhtml') and restored['changed'] is False, restored
    assert abs(restored['progression'] - crossed['progression']) < .02, (crossed, restored)
    assert not page.evaluate("readerMessages.some(m=>m.type==='position' && m.changed)")
    page.mouse.wheel(0, -1200)
    wait_for_chapter('one.xhtml')
    page.evaluate('window.reader.destroy()')
    page.wait_for_timeout(350)
    assert not failures, failures
    print(json.dumps({'paged': True, 'reflowWithoutProgress': True, 'columns': True, 'search': len(matches), 'scrollProgress': True, 'continuousChapters': True, 'flowSwitchResume': True, 'coldScrollCfiResume': True, 'footnotes': True}))
    browser.close()
