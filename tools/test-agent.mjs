// Smoke test for the laptop agent: node tools/test-agent.mjs [host]
import { execSync } from 'node:child_process';

const host = process.argv[2] || '127.0.0.1';
const cursor = () => execSync('powershell -NoProfile -Command "Add-Type -A System.Windows.Forms; [System.Windows.Forms.Cursor]::Position | % { \\"$($_.X),$($_.Y)\\" }"').toString().trim();

const ws = new WebSocket(`ws://${host}:8765`);
const replies = [];
ws.onmessage = (e) => replies.push(e.data);
await new Promise((ok, fail) => { ws.onopen = ok; ws.onerror = fail; });

const before = cursor();
ws.send('hello');
ws.send('m 0.5 0.5');
await new Promise((r) => setTimeout(r, 300));
const center = cursor();
ws.send('m 0 0\nping');
await new Promise((r) => setTimeout(r, 300));
const corner = cursor();
ws.send('bogus');
await new Promise((r) => setTimeout(r, 300));
const [bx, by] = before.split(',');
ws.close();
console.log({ before, center, corner, replies });
execSync(`powershell -NoProfile -Command "Add-Type -A System.Windows.Forms; [System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point(${bx},${by})"`);
