// End-to-end test: drive the browser terminal like a user would.
//
//   node web/tests/e2e.cjs [URL] [--screenshot FILE]
//
// Needs Playwright with Chromium.  Run by web/tests/run.sh, which starts
// the compose stack first.

const { chromium } = require('playwright');

const args = process.argv.slice(2);
const shotIndex = args.indexOf('--screenshot');
const screenshot = shotIndex >= 0 ? args.splice(shotIndex, 2)[1] : null;
const url = args[0] || 'http://localhost:8080/';

let failures = 0;
function check(name, ok, detail = '') {
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${ok ? '' : `\n     ${detail}`}`);
  if (!ok) failures++;
}

// The terminal draws on a canvas, so read its text from xterm.js's
// buffer, which ttyd exposes as window.term.
async function screenText(page) {
  return page.evaluate(() => {
    // ttyd creates the terminal after fetching its token, which can be
    // after the page has loaded; until then there is no text.
    if (!window.term) return '';
    const buf = window.term.buffer.active;
    const lines = [];
    for (let i = 0; i < buf.length; i++) {
      lines.push(buf.getLine(i).translateToString(true));
    }
    return lines.join('\n');
  });
}

async function waitForText(page, text, timeout = 10000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    if ((await screenText(page)).includes(text)) return true;
    await page.waitForTimeout(100);
  }
  return false;
}

// Count occurrences, to wait for the Nth prompt rather than the first.
async function waitForCount(page, text, n, timeout = 10000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    if ((await screenText(page)).split(text).length - 1 >= n) return true;
    await page.waitForTimeout(100);
  }
  return false;
}

async function openTerminal(context) {
  const page = await context.newPage();
  await page.goto(url);
  const ready = await waitForText(page, 'sandbox> ');
  return { page, ready };
}

async function main() {
const browser = await chromium.launch();
const context = await browser.newContext({ viewport: { width: 1000, height: 600 } });

try {
  const { page, ready } = await openTerminal(context);
  check('terminal shows the banner and a prompt', ready, await screenText(page));

  let prompts = 1;
  async function evaluate(input) {
    await page.keyboard.type(input);
    await page.keyboard.press('Enter');
    prompts++;
    await waitForCount(page, 'sandbox> ', prompts);
    return screenText(page);
  }

  let text = await evaluate('(+ 1 2)');
  check('arithmetic', /\(\+ 1 2\)\s*\n3\n/.test(text), text);

  text = await evaluate('(define (fact n) (if (= n 0) 1 (* n (fact (- n 1)))))');
  text = await evaluate('(fact 20)');
  check('definitions persist', text.includes('2432902008176640000'), text);

  text = await evaluate(
    "(define-syntax grab (lambda (x) (syntax-case x () ((_ t) (datum->syntax #'t 'getpid))))) ((cond (1 => grab)))");
  prompts++;  // two expressions on one line: two prompts
  await waitForCount(page, 'sandbox> ', prompts);
  text = await screenText(page);
  check('macro escape is refused', text.includes('does not belong to the sandbox'), text);

  text = await evaluate('(system "id")');
  check('host procedures are unbound', text.includes('Unbound variable: system'), text);

  // Ctrl-C during a long evaluation returns to the prompt.
  await page.keyboard.type('(sleep 60)');
  await page.keyboard.press('Enter');
  await page.waitForTimeout(500);
  await page.keyboard.press('Control+C');
  prompts++;
  const back = await waitForCount(page, 'sandbox> ', prompts, 5000);
  text = await screenText(page);
  check('Ctrl-C ends a long evaluation', back && text.includes(';;; Interrupted.'), text);

  // Arrow keys send escape sequences, which the input screen refuses.
  await page.keyboard.press('ArrowUp');
  text = await evaluate('');
  check('escape sequences are rejected', text.includes('arrow and function keys'), text);

  text = await evaluate('(string-length "é€😀")');
  check('non-ASCII input', /\n3\n/.test(text), text);

  text = await evaluate('(display "still here")');
  check('session continues', text.includes('still here'), text);

  if (screenshot) await page.screenshot({ path: screenshot });
  await page.close();

  // Per-IP limit in the proxy: three terminals at once, not four.
  const pages = [];
  for (let i = 0; i < 3; i++) pages.push(await openTerminal(context));
  check('three terminals per client are allowed', pages.every(p => p.ready));
  const fourth = await openTerminal(context);
  check('a fourth terminal from the same client is refused', !fourth.ready,
        await screenText(fourth.page));
  for (const p of [...pages, fourth]) await p.page.close();
} finally {
  await browser.close();
}

console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
}

main().catch((e) => { console.error(e); process.exit(1); });
