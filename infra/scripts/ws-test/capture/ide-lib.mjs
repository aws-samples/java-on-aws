// Helpers for driving the workshop IDE in headless Chrome (used by ide.mjs).
import { chromium } from 'playwright-core';

const MASK = '123456789012';

// Chrome headless 1600x900 at 2x, signed in through the IdeUrl token.
export async function open(url) {
  const browser = await chromium.launch({
    channel: 'chrome', headless: true,
    args: ['--enable-webgl', '--ignore-gpu-blocklist', '--use-angle=metal'],
  });
  const ctx = await browser.newContext({ viewport: { width: 1600, height: 900 }, deviceScaleFactor: 2 });
  await ctx.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: new URL(url).origin });
  const page = await ctx.newPage();
  await page.goto(url);
  await page.waitForSelector('.monaco-workbench', { timeout: 60000 });
  await page.waitForTimeout(6000);
  return { browser, page };
}

// F1 goes to a focused terminal: open the palette from the title bar's command center.
export async function palette(page, cmd) {
  await page.locator('.command-center-quick-pick').first().click();
  await page.waitForSelector('.quick-input-widget input', { state: 'visible' });
  await page.keyboard.type('>' + cmd, { delay: 10 });
  await page.waitForTimeout(900);
  await page.keyboard.press('Enter');
  await page.waitForTimeout(1200);
}

// Type into the editor-area terminal (the Agent terminal), or the panel's active one.
export async function typeInTerminal(page, text, where = 'editor') {
  await page.locator(where === 'editor' ? '.editor-instance .xterm-helper-textarea'
    : '.part.panel .terminal-wrapper.active .xterm-helper-textarea').last().focus();
  await page.keyboard.type(text, { delay: 15 });
  await page.keyboard.press('Enter');
}

// Replace the account ID in every DOM text node before a screenshot.
export async function mask(page, account = process.env.WS_ACCOUNT) {
  if (!account) return;
  await page.evaluate(([a, m]) => {
    const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    for (let n; (n = w.nextNode());) if (n.nodeValue.includes(a)) n.nodeValue = n.nodeValue.replaceAll(a, m);
  }, [account, MASK]);
}

// Clear notifications and park the mouse on the empty activity bar (no hover tooltips).
export async function clearToasts(page) {
  await palette(page, 'Notifications: Clear All Notifications');
  await page.mouse.move(28, 820);
  await page.waitForTimeout(1500);
}

// Draw numbered red boxes over parts of the workbench, in the style of the setup pages'
// screenshots. boxes: [[selector, label], ...]; a selector that matches nothing is skipped.
export async function annotate(page, boxes) {
  await page.evaluate((list) => {
    for (const [selector, label] of list) {
      const el = document.querySelector(selector);
      if (!el) continue;
      const r = el.getBoundingClientRect();
      const box = document.createElement('div');
      Object.assign(box.style, {
        position: 'fixed', left: `${r.left + 4}px`, top: `${r.top + 4}px`,
        width: `${r.width - 8}px`, height: `${r.height - 8}px`,
        boxSizing: 'border-box', border: '3px solid #e8412c', borderRadius: '2px', zIndex: 100000,
        pointerEvents: 'none',
      });
      const tag = document.createElement('div');
      tag.textContent = label;
      Object.assign(tag.style, {
        position: 'absolute', right: '10px', bottom: '8px', color: '#e8412c',
        font: '600 30px -apple-system, "Segoe UI", sans-serif', background: 'rgba(255,255,255,0.85)',
        padding: '0 8px', borderRadius: '4px',
      });
      box.appendChild(tag);
      document.body.appendChild(box);
    }
  }, boxes);
}
