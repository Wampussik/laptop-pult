// Laptop Pult TV app. webOS 3.x runs Chromium 38, so this file sticks to ES5
// (no fetch, arrow functions, let/const, template strings).
(function () {
  'use strict';

  var PORT = 8765;

  // webOS remote key codes -> agent commands (see protocol in LaptopPult.ps1).
  // Windows virtual-key codes: https://learn.microsoft.com/windows/win32/inputdev/virtual-key-codes
  var KEYMAP = {
    37: 'k 0x25',            // left
    38: 'k 0x26',            // up
    39: 'k 0x27',            // right
    40: 'k 0x28',            // down
    461: 'k 0x1B',           // Back -> Esc
    33: 'k 0x21',            // CH+ -> Page Up
    34: 'k 0x22',            // CH- -> Page Down
    403: 'c r',              // red -> right click
    404: 'k 0x20',           // green -> Space (play/pause in players)
    405: 'k 0x46',           // yellow -> F (fullscreen in YouTube)
    415: 'k 0xB3',           // play -> media play/pause
    19: 'k 0xB3',            // pause -> media play/pause
    413: 'k 0xB2',           // stop -> media stop
    412: 'k 0x25',           // rewind -> left
    417: 'k 0x27',           // fast forward -> right
    49: 'combo 0x12 0x09',   // 1 -> Alt+Tab
    50: 'osk',               // 2 -> on-screen keyboard
    51: 'combo 0x5B 0x44',   // 3 -> show desktop
    52: 'k 0x5B',            // 4 -> Start menu
    53: 'k 0x0D',            // 5 -> Enter
    54: 'combo 0x12 0x25',   // 6 -> browser back
    55: 'k 0x74',            // 7 -> F5
    56: 'combo 0x11 0x57',   // 8 -> Ctrl+W
    57: 'k 0x08',            // 9 -> Backspace
    48: 'k 0x20'             // 0 -> Space
  };
  var KEY_OK = 13;
  var KEY_BACK = 461;
  var KEY_BLUE = 406;

  var $ = function (id) { return document.getElementById(id); };
  var video = $('hdmi');
  var pad = $('pad');
  var menu = $('menu');
  var statusEl = $('status');
  var statusText = $('status-text');
  var debugEl = $('debug');

  var settings = loadSettings();
  var ws = null;
  var connected = false;
  var pointerVisible = true;
  var pendingMove = null;
  var moveScheduled = false;
  var debugLines = [];
  var statusTimer = null;
  var retryTimer = null;
  var failures = 0;
  var scanning = false;
  var bridges = [];

  // ---------- settings ----------

  function loadSettings() {
    var s = { ip: '', hdmi: 1 };
    try {
      var saved = JSON.parse(localStorage.getItem('laptopPult') || '{}');
      for (var k in saved) if (saved.hasOwnProperty(k)) s[k] = saved[k];
    } catch (e) { /* defaults */ }
    // Debug panel is per-session only: always start hidden, toggle from the menu.
    s.debug = false;
    return s;
  }

  function saveSettings() {
    try { localStorage.setItem('laptopPult', JSON.stringify(settings)); } catch (e) { /* ignore */ }
  }

  // ---------- status & debug ----------

  function setStatus(text, state) {
    statusText.textContent = text;
    statusEl.className = state || '';
    clearTimeout(statusTimer);
    if (state === 'ok') {
      statusTimer = setTimeout(function () { statusEl.className = 'ok faded'; }, 3000);
    }
  }

  function debug(line) {
    if (window.console) console.log('[LaptopPult] ' + line);
    if (!settings.debug) return;
    debugLines.push(line);
    if (debugLines.length > 10) debugLines.shift();
    debugEl.textContent = debugLines.join('\n');
    if (connected) ws.send('log ' + line);
  }

  function applyDebug() {
    document.body.className = settings.debug ? 'debug' : '';
  }

  // ---------- HDMI picture ----------

  function setHdmi(n) {
    settings.hdmi = n;
    saveSettings();
    video.innerHTML = '<source src="ext://hdmi:' + n + '" type="service/webos-external">';
    video.load();
    debug('hdmi -> ext://hdmi:' + n);
    var buttons = menu.querySelectorAll('[data-hdmi]');
    for (var i = 0; i < buttons.length; i++) {
      buttons[i].className = buttons[i].getAttribute('data-hdmi') === String(n) ? 'active' : '';
    }
  }

  ['loadstart', 'loadedmetadata', 'playing', 'error', 'stalled', 'emptied'].forEach(function (name) {
    video.addEventListener(name, function () {
      var err = video.error ? ' code=' + video.error.code : '';
      debug('video ' + name + err);
    });
  });

  // ---------- connection ----------

  function send(cmd) {
    if (connected) ws.send(cmd);
  }

  function connect(ip) {
    clearTimeout(retryTimer);
    if (ws) {
      ws.onclose = null;
      try { ws.close(); } catch (e) { /* ignore */ }
    }
    connected = false;
    setStatus('Подключение к ' + ip + '…');
    var sock = new WebSocket('ws://' + ip + ':' + PORT);
    ws = sock;
    sock.onopen = function () {
      connected = true;
      failures = 0;
      settings.ip = ip;
      saveSettings();
      $('ip').value = ip;
      sock.send('hello');
    };
    sock.onmessage = function (e) {
      var msg = String(e.data);
      if (msg.indexOf('hello ') === 0) setStatus('Ноутбук: ' + msg.substr(6), 'ok');
      else if (msg.indexOf('mon ') === 0) setStatus('Монитор ' + msg.substr(4), 'ok');
      else if (msg.indexOf('err') === 0) debug(msg);
    };
    sock.onclose = function () {
      if (sock !== ws) return;
      var wasConnected = connected;
      connected = false;
      failures++;
      setStatus(wasConnected ? 'Связь с ноутбуком потеряна' : 'Ноутбук не отвечает: ' + ip, 'bad');
      // After a few failed attempts the laptop may have a new IP: rescan the network.
      if (failures >= 3) {
        failures = 0;
        retryTimer = setTimeout(discover, 2000);
      } else {
        retryTimer = setTimeout(function () { connect(ip); }, 2000);
      }
    };
  }

  setInterval(function () { send('ping'); }, 5000);

  function lunaCall(uri, params, cb) {
    try {
      var bridge = new PalmServiceBridge();
      bridges.push(bridge);
      bridge.onservicecallback = function (msg) {
        bridges.splice(bridges.indexOf(bridge), 1);
        var res = null;
        try { res = JSON.parse(msg); } catch (e) { /* ignore */ }
        cb(res);
      };
      bridge.call(uri, JSON.stringify(params || {}));
    } catch (e) {
      cb(null);
    }
  }

  function ownSubnets(cb) {
    lunaCall('luna://com.palm.connectionmanager/getStatus', {}, function (res) {
      var nets = [];
      ['wifi', 'wired'].forEach(function (k) {
        var ip = res && res[k] && res[k].ipAddress;
        if (ip) nets.push(ip.split('.').slice(0, 3).join('.'));
      });
      debug('tv subnets: ' + (nets.join(', ') || 'unknown'));
      ['192.168.0', '192.168.1', '192.168.31', '10.0.0'].forEach(function (n) {
        if (nets.indexOf(n) < 0) nets.push(n);
      });
      cb(nets);
    });
  }

  function probe(ip, cb) {
    var xhr = new XMLHttpRequest();
    var done = false;
    var finish = function (ok) { if (!done) { done = true; cb(ok); } };
    xhr.open('GET', 'http://' + ip + ':' + PORT + '/ping', true);
    xhr.timeout = 1500;
    xhr.onload = function () { finish(xhr.responseText.indexOf('LaptopPult') >= 0); };
    xhr.onerror = xhr.ontimeout = function () { finish(false); };
    xhr.send();
  }

  function discover() {
    if (scanning) return;
    scanning = true;
    setStatus('Ищу ноутбук в сети…');
    ownSubnets(function (nets) {
      var queue = [];
      if (settings.ip) queue.push(settings.ip);
      nets.forEach(function (n) {
        for (var i = 1; i < 255; i++) queue.push(n + '.' + i);
      });
      var found = false;
      var active = 0;
      var next = function () {
        while (!found && active < 48 && queue.length) {
          (function (ip) {
            active++;
            probe(ip, function (ok) {
              active--;
              if (ok && !found) {
                found = true;
                scanning = false;
                debug('found agent at ' + ip);
                connect(ip);
              }
              next();
            });
          })(queue.shift());
        }
        if (!found && active === 0 && !queue.length) {
          scanning = false;
          setStatus('Ноутбук не найден. Запущен ли LaptopPult? Синяя кнопка — меню', 'bad');
          retryTimer = setTimeout(discover, 10000);
        }
      };
      next();
    });
  }

  // ---------- pointer ----------

  function flushMove() {
    moveScheduled = false;
    if (!pendingMove) return;
    send('m ' + pendingMove[0].toFixed(4) + ' ' + pendingMove[1].toFixed(4));
    pendingMove = null;
  }

  pad.addEventListener('mousemove', function (e) {
    pendingMove = [e.clientX / window.innerWidth, e.clientY / window.innerHeight];
    if (!moveScheduled) {
      moveScheduled = true;
      requestAnimationFrame(flushMove);
    }
  });

  pad.addEventListener('mousedown', function (e) {
    flushMove();
    debug('mousedown ' + e.button + ' @' + e.clientX + ',' + e.clientY);
    send('d ' + (e.button === 2 ? 'r' : 'l'));
    e.preventDefault();
  });

  pad.addEventListener('mouseup', function (e) {
    debug('mouseup ' + e.button);
    send('u ' + (e.button === 2 ? 'r' : 'l'));
    e.preventDefault();
  });

  pad.addEventListener('contextmenu', function (e) { e.preventDefault(); });

  pad.addEventListener('mousewheel', function (e) {
    debug('wheel ' + e.wheelDelta);
    send('w ' + (e.wheelDelta > 0 ? 120 : -120));
    e.preventDefault();
  });

  // webOS fires this when the Magic Remote pointer appears or hides (e.g. after arrow keys).
  document.addEventListener('cursorStateChange', function (e) {
    pointerVisible = !!(e.detail && e.detail.visibility);
    debug('pointer ' + (pointerVisible ? 'visible' : 'hidden'));
  });

  // ---------- keys ----------

  function menuOpen() {
    return menu.className.indexOf('hidden') < 0;
  }

  function toggleMenu(open) {
    menu.className = open ? '' : 'hidden';
    if (!open && document.activeElement) document.activeElement.blur();
  }

  document.addEventListener('keydown', function (e) {
    var code = e.keyCode;
    debug('key ' + code + (pointerVisible ? ' (pointer)' : ''));

    if (code === KEY_BLUE) {
      toggleMenu(!menuOpen());
      e.preventDefault();
      return;
    }

    if (menuOpen()) {
      if (code === KEY_BACK) {
        toggleMenu(false);
        e.preventDefault();
      } else if (code === KEY_OK && document.activeElement === $('text')) {
        sendText();
        e.preventDefault();
      }
      return;
    }

    if (code === KEY_OK) {
      // With the pointer on screen OK arrives as mousedown/mouseup; otherwise treat it as Enter.
      if (!pointerVisible) send('k 0x0D');
      e.preventDefault();
      return;
    }

    if (KEYMAP[code]) {
      send(KEYMAP[code]);
      e.preventDefault();
    }
  });

  // ---------- menu ----------

  function sendText() {
    var input = $('text');
    if (input.value) {
      send('t ' + input.value);
      input.value = '';
    }
  }

  menu.addEventListener('click', function (e) {
    var t = e.target;
    var cmd = t.getAttribute('data-cmd');
    var hdmi = t.getAttribute('data-hdmi');
    var action = t.getAttribute('data-action');
    if (cmd === 'text') sendText();
    else if (cmd) send(cmd);
    else if (hdmi) setHdmi(parseInt(hdmi, 10));
    else if (action === 'reconnect') {
      var ip = $('ip').value.trim();
      failures = 0;
      if (ip) connect(ip); else discover();
    } else if (action === 'debug') {
      settings.debug = !settings.debug;
      saveSettings();
      applyDebug();
    }
  });

  // ---------- start ----------

  applyDebug();
  setHdmi(settings.hdmi);
  $('ip').value = settings.ip;
  if (settings.ip) connect(settings.ip); else discover();
})();
