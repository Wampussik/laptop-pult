// Evaluate an expression in the running TV app via the webOS remote debugger:
//   node tools/tv-eval.mjs "<js expression>" [tvIp]
const expr = process.argv[2];
const tv = process.argv[3] || '192.168.0.218';
const targets = await (await fetch(`http://${tv}:9998/json`)).json();
const page = targets.find((t) => t.title === 'Laptop Pult') || targets[0];
const ws = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((ok, fail) => { ws.onopen = ok; ws.onerror = fail; });
ws.onmessage = (e) => {
  const msg = JSON.parse(e.data);
  if (msg.id !== 1) return;
  const r = msg.result;
  console.log(r.wasThrown ? 'THROWN: ' + JSON.stringify(r.result) : JSON.stringify(r.result.value, null, 2));
  ws.close();
};
ws.send(JSON.stringify({ id: 1, method: 'Runtime.evaluate', params: { expression: expr, returnByValue: true } }));
