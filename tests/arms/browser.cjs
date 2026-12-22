// Проверка HTML, сформированного PHPUnit. Запуск из корня wsus с Playwright и Chrome.
const { chromium } = require('playwright');
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

/** Проверяет клики и повторную загрузку без обращения к сети и к БД. */
async function checkPanel() {
    const browser = await chromium.launch({channel: 'chrome', headless: true});
    try {
        const page = await browser.newPage({viewport: {width: 520, height: 700}});
        page.setDefaultTimeout(5000);
        const errors = [];
        page.on('pageerror', e => errors.push(e.message));
        const read = name => fs.readFileSync(path.join(process.env.WSUS_TEST_HTML, name + '.html'), 'utf8');
        let calls = 0;
        // Сначала ошибка, затем изменившийся отчёт, при новом открытии уже пустой список.
        await page.route('**/*', route => {
            const url = new URL(route.request().url());
            if (url.hostname !== 'arms.test') return route.abort();
            if (url.pathname === '/') {
                return route.fulfill({contentType: 'text/html', body: '<meta charset=utf-8><main></main>'});
            }
            if (url.searchParams.get('panel') !== 'details') return route.abort();
            calls++;
            const body = calls === 1 ? '<span class="wsus-error">Нет доступа</span>'
                : read(calls === 2 ? 'details' : 'empty');
            return route.fulfill({contentType: 'text/html; charset=utf-8', body});
        });
        await page.goto('http://arms.test/');
        await page.addScriptTag({path: path.join(process.env.ARMS_ROOT, 'vendor/bower-asset/jquery/dist/jquery.min.js')});
        const load = () => page.evaluate(html => $('main').html(html).length, read('summary'));
        const click = group => page.locator('[data-group=' + group + ']').click();
        const rows = () => page.locator('tbody tr:visible').count();
        await load();
        await click('pending');
        await page.getByText('Нет доступа').waitFor();
        await click('pending');
        await page.waitForSelector('tbody tr:visible');
        assert.equal(await rows(), 2);
        assert.equal(await page.locator('tbody tr').first().locator('td').nth(1).textContent(), 'Ошибка KB');
        await click('reboot');
        assert.equal(await rows(), 1);
        await click('reboot');
        assert.equal(await rows(), 0);
        assert.equal(calls, 2);
        await load();
        await click('pending');
        await page.getByText('Список уже пуст').waitFor();
        assert.equal(await rows(), 0);
        assert.equal(calls, 3);
        assert.deepEqual(errors, []);
        console.log('OK: повтор запроса, смена отчёта, переключение групп, сворачивание и пустой список');
    } finally {
        await browser.close();
    }
}

checkPanel().catch(error => { console.error(error); process.exitCode = 1; });
