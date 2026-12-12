import Foundation

extension Screenshots {
    /// Platform's browser driver (`tools/web-drive.mjs`), which the web helper runs with `--drive` for a worker's
    /// `browse`: it uses the app in a throwaway headless browser through the DevTools protocol (Node 22's WebSocket, so it
    /// downloads and installs nothing), one step at a time, and prints what happened, what the page shows, its console
    /// errors and the pictures it took. Only pages on this Mac open (a local server, or files in the repository); a click
    /// that leads anywhere else is stopped.
    static var webDriveScript: String {
        #"""
        // Written by Platform: drives a web app in a throwaway headless browser for an agent.
        // Usage: node web-drive.mjs --browser <path> --profile <dir> --base <url> --files <repository> --out <dir>
        //          [--outer-sandbox] -- <step> ...
        // Steps (each verb takes the words after it):
        //   open <path>  click <target>  type <target> <text>  press <key>  select <target> <option>  hover <target>
        //   scroll <down|up|top|bottom|pixels>  wait <ms|text>  back  phone  desktop  text  shot <name>
        // A target is the visible text of a button, link or field (its label, placeholder or aria-label), or a CSS selector.
        // Prints each step, then what the page shows, its console errors and the pictures taken. Only pages on this Mac open.
        import { spawn } from 'node:child_process';
        import fs from 'node:fs';
        import path from 'node:path';

        const option = (name) => { const i = process.argv.indexOf(name); return i > 0 ? process.argv[i + 1] : undefined; };
        const browserPath = option('--browser'), profile = option('--profile'), base = (option('--base') || '').replace(/\/$/, ''), out = option('--out');
        // Inside Platform's sandbox (which confines the whole browser: no writes outside the worktree, no credentials, only this
        // Mac on the network) Chrome can't start its own, so it runs without it.
        const outerSandbox = process.argv.includes('--outer-sandbox');
        // Pages open only from this Mac: a local server, or files inside the repository.
        const filesRoot = option('--files') ? fs.realpathSync(option('--files')) : null;
        const words = process.argv.includes('--') ? process.argv.slice(process.argv.indexOf('--') + 1) : [];
        const arity = { open: 1, click: 1, type: 2, press: 1, select: 2, hover: 1, scroll: 1, wait: 1, back: 0, phone: 0, desktop: 0, text: 0, shot: 1 };
        const steps = [];
        for (let i = 0; i < words.length;) {
          const verb = words[i].toLowerCase();
          if (!(verb in arity)) { fail(`Unknown step "${words[i]}". Steps: ${Object.keys(arity).join(', ')}.`); }
          const args = words.slice(i + 1, i + 1 + arity[verb]);
          if (args.length < arity[verb]) fail(`"${verb}" needs ${arity[verb]} value${arity[verb] > 1 ? 's' : ''}.`);
          steps.push({ verb, args }); i += 1 + arity[verb];
        }
        if (!steps.length || steps[0].verb !== 'open') steps.unshift({ verb: 'open', args: ['/'] });

        function fail(message) { console.log(message); process.exit(2); }
        const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

        // The browser, with its DevTools endpoint.
        const headlessShell = browserPath.endsWith('chrome-headless-shell');
        const chrome = spawn(browserPath, [
          ...(headlessShell ? [] : ['--headless=new']), ...(outerSandbox ? ['--no-sandbox'] : []), '--remote-debugging-port=0', `--user-data-dir=${profile}`, '--no-first-run',
          '--no-default-browser-check', '--disable-gpu', '--use-mock-keychain', '--password-store=basic', '--disable-background-networking',
          '--disable-component-update', '--disable-sync', '--disable-extensions', '--disable-default-apps', '--no-pings',
          '--metrics-recording-only', '--hide-scrollbars', '--mute-audio', 'about:blank',
        ], { stdio: ['ignore', 'ignore', 'pipe'] });
        const stopBrowser = () => { try { chrome.kill('SIGKILL'); } catch {} };
        process.on('exit', stopBrowser);
        const endpoint = await new Promise((resolve, reject) => {
          let text = '';
          const timer = setTimeout(() => reject(new Error('The browser did not start within 30 seconds.')), 30000);
          chrome.stderr.on('data', (d) => { text += d; const m = text.match(/DevTools listening on (ws:\/\/\S+)/); if (m) { clearTimeout(timer); resolve(m[1]); } });
          chrome.on('exit', () => { clearTimeout(timer); reject(new Error('The browser quit: ' + text.slice(-400))); });
        }).catch((e) => fail(e.message));

        // A minimal DevTools Protocol client.
        const socket = new WebSocket(endpoint);
        await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = () => reject(new Error('No DevTools connection.')); })
          .catch((e) => fail(e.message));
        let quitting = false;
        socket.onclose = () => { if (!quitting) { console.log('FAILED: the browser closed unexpectedly.'); process.exit(1); } };
        chrome.on('exit', (code, signal) => { if (!quitting) { console.log(`FAILED: the browser quit (${signal || 'exit ' + code}).`); process.exit(1); } });
        let nextID = 0;
        const pending = new Map();
        const listeners = [];
        socket.onmessage = (event) => {
          const message = JSON.parse(event.data);
          if (message.id && pending.has(message.id)) {
            const { resolve, reject } = pending.get(message.id); pending.delete(message.id);
            message.error ? reject(new Error(message.error.message)) : resolve(message.result);
          } else if (message.method) for (const listener of listeners) listener(message);
        };
        const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
          const id = ++nextID; pending.set(id, { resolve, reject });
          socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
        });
        const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
        const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
        const page = (method, params) => send(method, params, sessionId);

        const problems = [];
        let lastDocument = null, failedDocument = null;
        let inflight = new Set();
        listeners.push(({ method, params, sessionId: from }) => {
          if (from !== sessionId) return;
          if (method === 'Runtime.exceptionThrown') problems.push('Uncaught: ' + (params.exceptionDetails.exception?.description || params.exceptionDetails.text).split('\n')[0]);
          if (method === 'Runtime.consoleAPICalled' && ['error', 'assert'].includes(params.type)) {
            problems.push('console.error: ' + params.args.map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 300));
          }
          if (method === 'Log.entryAdded' && params.entry.level === 'error') problems.push(params.entry.text + (params.entry.url ? ` (${params.entry.url})` : ''));
          if (method === 'Network.requestWillBeSent') inflight.add(params.requestId);
          if (method === 'Network.responseReceived' && params.type === 'Document' && !params.response.url.startsWith('data:')) lastDocument = params.response;
          if (method === 'Network.loadingFailed' && params.type === 'Document' && !params.canceled) failedDocument = params.errorText;
          if (method === 'Network.loadingFinished' || method === 'Network.loadingFailed') inflight.delete(params.requestId);
        });
        for (const domain of ['Page', 'Runtime', 'Log', 'Network']) await page(`${domain}.enable`);

        async function evaluate(expression) {
          const result = await page('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
          if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description || result.exceptionDetails.text);
          return result.result.value;
        }
        async function settle() {
          const start = Date.now();
          while (Date.now() - start < 10000) {
            const ready = await evaluate('document.readyState').catch(() => 'loading');
            if (ready === 'complete' && inflight.size === 0) { await sleep(300); if (inflight.size === 0) break; }
            await sleep(100);
          }
          inflight = new Set();
        }
        async function viewport(phone) {
          await page('Emulation.setDeviceMetricsOverride', phone
            ? { width: 390, height: 844, deviceScaleFactor: 2, mobile: true }
            : { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
          await page('Emulation.setTouchEmulationEnabled', { enabled: phone });
        }

        // Finds a target by selector or by what it says, scrolls it into view and returns where it is.
        const finder = `(target) => {
          const visible = (el) => { const r = el.getBoundingClientRect(), s = getComputedStyle(el); return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none'; };
          const name = (el) => (el.getAttribute('aria-label') || (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' ? '' : el.innerText) || el.value || el.placeholder || el.title || el.getAttribute('alt') || '').trim().replace(/\\s+/g, ' ');
          let el = null;
          try { el = [...document.querySelectorAll(target)].find(visible) || null; } catch {}
          if (!el) {
            const want = target.trim().replace(/\\s+/g, ' ').toLowerCase();
            const controls = [...document.querySelectorAll('button, a, input, textarea, select, summary, [role=button], [role=link], [role=tab], [role=menuitem], [role=checkbox], [role=radio], [role=switch], [role=option], [contenteditable=true]')].filter(visible);
            el = controls.find((c) => name(c).toLowerCase() === want) || controls.find((c) => (c.placeholder || '').toLowerCase() === want);
            if (!el) for (const label of document.querySelectorAll('label')) {
              if (visible(label) && label.innerText.trim().toLowerCase().replace(/\\s+/g, ' ') === want && label.control) { el = label.control; break; }
            }
            el = el || controls.find((c) => name(c).toLowerCase().includes(want)) || controls.find((c) => (c.placeholder || '').toLowerCase().includes(want));
            if (!el) {
              const texts = [...document.querySelectorAll('body *')].filter((e) => visible(e) && (e.innerText || '').toLowerCase().includes(want));
              el = texts.find((e) => ![...e.children].some((c) => texts.includes(c))) || null;
            }
          }
          if (!el) return null;
          el.scrollIntoView({ block: 'center', inline: 'center' });
          const r = el.getBoundingClientRect();
          window.__platformTarget = el;
          return { x: r.left + r.width / 2, y: r.top + r.height / 2, what: el.tagName.toLowerCase() + (name(el) ? ' "' + name(el).slice(0, 60) + '"' : '') };
        }`;
        const controlsOnPage = `[...document.querySelectorAll('button, a, input, textarea, select, [role=button], [role=link], [role=tab]')]
          .filter((el) => el.getBoundingClientRect().width > 0)
          .map((el) => (el.getAttribute('aria-label') || el.innerText || el.placeholder || el.value || el.name || el.tagName.toLowerCase()).trim().replace(/\\s+/g, ' ').slice(0, 40))
          .filter(Boolean).slice(0, 25)`;
        async function find(target) {
          const found = await evaluate(`(${finder})(${JSON.stringify(target)})`);
          if (!found) {
            const seen = await evaluate(controlsOnPage).catch(() => []);
            throw new Error(`Couldn't find "${target}" on ${await evaluate('location.href')}.` + (seen.length ? ` Buttons, links and fields there: ${seen.map((s) => `"${s}"`).join(', ')}.` : ''));
          }
          await sleep(50);
          return found;
        }
        async function mouse(type, x, y) {
          await page('Input.dispatchMouseEvent', { type, x, y, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: type === 'mouseMoved' ? 0 : 1 });
        }
        const keys = {
          enter: ['Enter', 13, '\r'], tab: ['Tab', 9], escape: ['Escape', 27], esc: ['Escape', 27], backspace: ['Backspace', 8], delete: ['Delete', 46],
          space: [' ', 32, ' '], arrowdown: ['ArrowDown', 40], arrowup: ['ArrowUp', 38], arrowleft: ['ArrowLeft', 37], arrowright: ['ArrowRight', 39],
          down: ['ArrowDown', 40], up: ['ArrowUp', 38], left: ['ArrowLeft', 37], right: ['ArrowRight', 39], home: ['Home', 36], end: ['End', 35],
          pagedown: ['PageDown', 34], pageup: ['PageUp', 33],
        };
        function allowed(url) {
          try {
            const u = new URL(url);
            if (u.protocol === 'http:' || u.protocol === 'https:') return ['localhost', '127.0.0.1', '[::1]', '0.0.0.0'].includes(u.hostname);
            if (u.protocol !== 'file:' || !filesRoot) return false;
            let file = decodeURIComponent(u.pathname);
            try { file = fs.realpathSync(file); } catch { file = path.resolve(file); }
            return file === filesRoot || file.startsWith(filesRoot + path.sep);
          } catch { return false; }
        }
        // Where the page is (an error page still has the address it tried), and how it answered.
        async function where() {
          const { currentIndex, entries } = await page('Page.getNavigationHistory');
          return entries[currentIndex]?.url || 'about:blank';
        }
        async function stayInApp() {
          const url = await where();
          if (url === 'about:blank' || allowed(url)) return url;
          await page('Page.navigate', { url: 'about:blank' });
          throw new Error(`That went to ${url}, which isn't the app on this Mac; browse only uses the app.`);
        }
        async function loaded(url) {
          if (failedDocument) { const why = failedDocument; failedDocument = null; throw new Error(`${url} didn't load (${why}).${/REFUSED|EMPTY_RESPONSE/.test(why) ? ' Nothing answered there.' : ''}`); }
          return lastDocument && lastDocument.status >= 400 ? ` (HTTP ${lastDocument.status} ${lastDocument.statusText || ''})`.replace(/ \)$/, ')') : '';
        }

        const pictures = [];
        let failed = false;
        await viewport(false);
        try {
          for (const { verb, args } of steps) {
            const [a, b] = args;
            const documentBefore = lastDocument;
            if (verb === 'open') {
              const url = /^[a-z]+:/i.test(a) ? a : base.startsWith('file:') && (a === '/' || a === '') ? base + '/index.html' : base + (a.startsWith('/') ? a : '/' + a);
              if (!allowed(url)) throw new Error(`Only the app on this Mac opens here (a local server, or files in the repository), not ${url}.`);
              inflight = new Set(); lastDocument = null; failedDocument = null;
              await page('Page.navigate', { url });
              await settle();
              const status = await loaded(url);
              console.log(`open ${a} → ${await stayInApp()}${status}`);
            } else if (verb === 'click' || verb === 'hover') {
              const at = await find(a);
              await mouse('mouseMoved', at.x, at.y);
              if (verb === 'click') { await mouse('mousePressed', at.x, at.y); await mouse('mouseReleased', at.x, at.y); await settle(); }
              console.log(`${verb} ${at.what}`);
            } else if (verb === 'type') {
              const at = await find(a);
              await mouse('mouseMoved', at.x, at.y); await mouse('mousePressed', at.x, at.y); await mouse('mouseReleased', at.x, at.y);
              await evaluate(`(() => { const el = window.__platformTarget; el.focus(); if (el.select) el.select(); else document.execCommand('selectAll'); })()`);
              await page('Input.insertText', { text: b });
              await settle();
              console.log(`type ${JSON.stringify(b)} into ${at.what}`);
            } else if (verb === 'press') {
              const key = keys[a.toLowerCase()] || (a.length === 1 ? [a, a.toUpperCase().charCodeAt(0), a] : null);
              if (!key) throw new Error(`Unknown key "${a}". Keys: Enter, Tab, Escape, Backspace, Delete, Space, arrows, Home, End, PageUp, PageDown or one character.`);
              const [name, code, text] = key;
              await page('Input.dispatchKeyEvent', { type: text ? 'keyDown' : 'rawKeyDown', key: name, code: name.length === 1 ? undefined : name, windowsVirtualKeyCode: code, text });
              await page('Input.dispatchKeyEvent', { type: 'keyUp', key: name, windowsVirtualKeyCode: code });
              await settle();
              console.log(`press ${name === ' ' ? 'Space' : name}`);
            } else if (verb === 'select') {
              const at = await find(a);
              const chosen = await evaluate(`(() => { const el = window.__platformTarget; if (el.tagName !== 'SELECT') return null;
                const want = ${JSON.stringify(b)}.toLowerCase(); const o = [...el.options].find((o) => o.text.trim().toLowerCase() === want || o.value.toLowerCase() === want)
                  || [...el.options].find((o) => o.text.toLowerCase().includes(want));
                if (!o) return '';
                el.value = o.value; el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true })); return o.text; })()`);
              if (chosen === null) throw new Error(`${at.what} isn't a drop-down (select); click it and then the option instead.`);
              if (chosen === '') throw new Error(`${at.what} has no option "${b}".`);
              await settle();
              console.log(`select "${chosen}" in ${at.what}`);
            } else if (verb === 'scroll') {
              const by = { down: 'innerHeight * 0.8', up: '-innerHeight * 0.8', top: '-document.body.scrollHeight', bottom: 'document.body.scrollHeight' }[a.toLowerCase()] ?? Number(a);
              if (by === undefined || Number.isNaN(by)) throw new Error('scroll takes down, up, top, bottom or a number of pixels.');
              await evaluate(`window.scrollBy(0, ${by})`); await sleep(300);
              console.log(`scroll ${a}`);
            } else if (verb === 'wait') {
              if (/^\d+$/.test(a)) { await sleep(Math.min(Number(a), 30000)); console.log(`wait ${a}ms`); }
              else {
                const start = Date.now();
                while (!(await evaluate(`document.body && document.body.innerText.toLowerCase().includes(${JSON.stringify(a.toLowerCase())})`))) {
                  if (Date.now() - start > 15000) throw new Error(`"${a}" didn't appear within 15 seconds.`);
                  await sleep(200);
                }
                console.log(`wait for "${a}": there`);
              }
            } else if (verb === 'back') {
              await evaluate('history.back()'); await sleep(200); await settle();
              console.log(`back → ${await evaluate('location.href')}`);
            } else if (verb === 'phone' || verb === 'desktop') {
              await viewport(verb === 'phone'); await sleep(300);
              console.log(verb === 'phone' ? 'phone size (390×844)' : 'desktop size (1440×900)');
            } else if (verb === 'text') {
              console.log('text:\n' + (await evaluate('document.body ? document.body.innerText : ""')).trim().slice(0, 4000));
            } else if (verb === 'shot') {
              pictures.push(await shoot(a));
            }
            if (verb !== 'open') {
              // A click or key that went somewhere: still the app, and did it load?
              const url = await stayInApp();
              if (lastDocument !== documentBefore || failedDocument) { const status = await loaded(url); if (status) console.log(`  → ${url}${status}`); }
            }
          }
        } catch (error) {
          failed = true;
          console.log('FAILED: ' + error.message);
        }

        async function shoot(name) {
          const safe = String(name).replace(/[^A-Za-z0-9._-]+/g, '-').replace(/^-+|-+$/g, '') || 'page';
          const file = path.join(out, safe.endsWith('.png') ? safe : safe + '.png');
          const { data } = await page('Page.captureScreenshot', { format: 'png' });
          fs.mkdirSync(out, { recursive: true });
          fs.writeFileSync(file, Buffer.from(data, 'base64'));
          return file;
        }

        // What the page shows now.
        try {
          pictures.push(await shoot(failed ? 'failed' : 'after'));
          console.log(`\nNow at ${await where()} — "${await evaluate('document.title')}"`);
          const text = (await evaluate('document.body ? document.body.innerText : ""')).trim().replace(/\n{3,}/g, '\n\n');
          console.log('Page text' + (text.length > 1500 ? ' (first 1500 characters)' : '') + ':\n' + (text.slice(0, 1500) || '(none)'));
        } catch (error) { console.log('The page could not be read: ' + error.message); }
        const unique = [...new Set(problems)];
        console.log(unique.length ? `\nConsole errors (${unique.length}):\n` + unique.slice(0, 20).map((p) => '- ' + p).join('\n') : '\nNo console errors.');
        console.log('\nPictures (open each with the Read tool):\n' + pictures.join('\n'));
        quitting = true;
        socket.onclose = null;
        socket.close();
        stopBrowser();
        process.exit(failed ? 1 : 0);

        """#
    }
}
