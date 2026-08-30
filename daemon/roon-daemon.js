// Bridges the Roon Core API (discovered on the local network, paired as a
// Roon extension) to a small localhost-only HTTP API consumed by the
// xpresso.roon Omarchy bar widget.
//
// Endpoints (all GET, JSON unless noted):
//   /status                          paired state + zones with now-playing
//   /control?zone=ID&action=A        A: play|pause|playpause|stop|next|previous
//   /seek?zone=ID&pos=SECONDS        absolute seek in the zone
//   /browse?zone=ID[&item_key=K][&input=TEXT][&pop_all=1][&pop_levels=N]
//                                    walk the Roon browse hierarchy
//   /image?key=K[&w=N&h=N]           album art (binary image response)
//
// Pairing: on first run this daemon appears in Roon > Settings > Extensions
// as "Omarchy Bar" and must be enabled there once. The auth token is stored
// in config.json next to this file (the systemd unit sets the working dir).
// The core's last-seen address is cached alongside it in last-core.json.

"use strict";

// config.json holds the Roon pairing token, so nothing this daemon writes
// should be group- or world-readable.
process.umask(0o077);

const http = require("http");
const fs = require("fs");
const path = require("path");

const RoonApi = require("node-roon-api");
const RoonApiStatus = require("node-roon-api-status");
const RoonApiTransport = require("node-roon-api-transport");
const RoonApiBrowse = require("node-roon-api-browse");
const RoonApiImage = require("node-roon-api-image");

const PORT = 9377;
const HOST = "127.0.0.1";

// Direct connection to the Roon Core, bypassing SOOD multicast discovery
// (whose UDP replies the firewall can drop). Roon 2.x serves the core API
// websocket on port 9330.
const ROON_HOST = process.env.ROON_HOST || "";
const ROON_PORT = parseInt(process.env.ROON_PORT, 10) || 9330;

let core = null;
let zones = [];
const seekPositions = {}; // zone_id -> latest seek_position (seconds)

function upsertZone(zone) {
  const i = zones.findIndex((z) => z.zone_id === zone.zone_id);
  if (i >= 0) zones[i] = zone;
  else zones.push(zone);
}

const roon = new RoonApi({
  extension_id: "com.omarchy.roon-bar-widget",
  display_name: "Omarchy Bar",
  display_version: "1.0.0",
  publisher: "Omarchy user",
  email: "omarchy@localhost",
  log_level: "none",

  core_paired: function (c) {
    core = c;

    const t = c.moo && c.moo.transport;
    if (t && t.host) {
      console.log('paired with "' + c.display_name + '" at ' + t.host + ":" + t.port);
      writeCache(t.host, t.port, c.display_name);
    }
    stopDiscovery();
    diag.code = null;
    diag.attempts = 0;
    diag.opened = true;
    diag.lastPairedAt = Date.now();
    diag.lastCoreName = c.display_name || null;
    firstFailureAt = 0;
    attemptStartedAt = 0;
    // Discovery can pair on a different socket than the one the direct loop is
    // holding; drop the loser rather than leaving it open.
    if (moo && c.moo && moo !== c.moo) abandon(moo);
    moo = c.moo || moo;

    core.services.RoonApiTransport.subscribe_zones(function (cmd, data) {
      if (cmd === "Subscribed") {
        zones = data.zones || [];
      } else if (cmd === "Changed") {
        if (data.zones_added) data.zones_added.forEach(upsertZone);
        if (data.zones_changed) data.zones_changed.forEach(upsertZone);
        if (data.zones_removed)
          zones = zones.filter((z) => !data.zones_removed.includes(z.zone_id));
        if (data.zones_seek_changed)
          data.zones_seek_changed.forEach((s) => {
            seekPositions[s.zone_id] = s.seek_position;
          });
      }
    });
  },

  core_unpaired: function () {
    core = null;
    zones = [];
    moo = null;
    attemptStartedAt = 0;
    firstFailureAt = 0;
    attemptIndex = 0;
    setTimeout(tick, 2000);
  },
});

const svcStatus = new RoonApiStatus(roon);
roon.init_services({
  required_services: [RoonApiTransport, RoonApiBrowse, RoonApiImage],
  provided_services: [svcStatus],
});
svcStatus.set_status("Serving the Omarchy bar widget", false);

// Connection strategy, in order of preference:
//   1. ROON_HOST from the environment, when set.
//   2. The address that last paired (cached in last-core.json), so a changed
//      DHCP lease heals itself instead of stranding the widget on a dead IP.
//   3. SOOD multicast discovery, once the direct addresses have had their
//      chance and none of them answered.
//
// Two library behaviours shape the loop below. Transport.close() only invokes
// onclose for a socket that actually opened -- it guards on _isonopencalled --
// so an attempt that fails outright, at boot before the network is up or
// against an address nothing answers on, dies silently and never calls back.
// And a connect that hangs (SYN with no reply, e.g. a core in standby) leaves
// transport.ws set for the kernel's full ~130s SYN timeout, which would block
// every retry behind it. So the watchdog drives the whole cycle on a timer and
// tears down stalled attempts itself rather than waiting to be told.

const CACHE_FILE = path.join(__dirname, "last-core.json");
const TICK_INTERVAL = 5000; // how often the watchdog reconsiders
const ATTEMPT_TIMEOUT = 8000; // abandon a connect that never resolves
const DISCOVERY_AFTER = 30000; // direct attempts failing this long -> SOOD

// Why we are not connected, surfaced at /status so the widget can say
// something specific ("is the Core powered on?") instead of a bare spinner.
// The error codes come off the WebSocket's own socket, so they distinguish a
// box that is off (EHOSTUNREACH) from one that is on but not serving Roon yet
// (ECONNREFUSED) from one that accepts nothing at all (a stalled SYN).
const diag = {
  target: null,
  code: null,
  attempts: 0,
  opened: false,
  discovering: false,
  lastPairedAt: null,
  lastCoreName: null,
};

let moo = null;
let attemptToken = 0;
let attemptStartedAt = 0;
let firstFailureAt = 0;
let attemptIndex = 0;
let discovering = false;

function readCache() {
  try {
    const c = JSON.parse(fs.readFileSync(CACHE_FILE, "utf8"));
    return c && c.host
      ? { host: c.host, port: Number(c.port) || ROON_PORT, name: c.name || null }
      : null;
  } catch (e) {
    return null;
  }
}

function writeCache(host, port, name) {
  port = Number(port) || ROON_PORT;
  const cur = readCache();
  if (cur && cur.host === host && cur.port === port && cur.name === name) return;
  try {
    fs.writeFileSync(
      CACHE_FILE,
      JSON.stringify({ host, port, name: name || null }, null, 2) + "\n"
    );
  } catch (e) {
    console.log("could not cache core address: " + e.message);
  }
}

function targets() {
  const out = [];
  const seen = {};
  const add = (h, p) => {
    if (!h || seen[h + ":" + p]) return;
    seen[h + ":" + p] = true;
    out.push({ host: h, port: p });
  };
  add(ROON_HOST, ROON_PORT);
  const cached = readCache();
  if (cached) add(cached.host, cached.port);
  return out;
}

// Close out an attempt's socket. Without this each retry orphans a WebSocket
// and the daemon grows without bound across a long outage.
function abandon(m) {
  if (!m || !m.transport) return;
  try {
    m.transport.close();
  } catch (e) {}
}

function attemptDirect() {
  const list = targets();
  if (!list.length) return false;
  const t = list[attemptIndex % list.length];
  const token = ++attemptToken;
  // Log the first few attempts, then once a minute, so a core that stays off
  // overnight does not bury everything else in the journal.
  if (attemptIndex < 3 || attemptIndex % 12 === 0)
    console.log("connecting to Roon Core at " + t.host + ":" + t.port);
  attemptIndex++;
  attemptStartedAt = Date.now();
  diag.target = { host: t.host, port: t.port };
  diag.opened = false;
  moo = roon.ws_connect({
    host: t.host,
    port: t.port,
    onclose: function () {
      attemptStartedAt = 0;
      setTimeout(tick, 2000);
    },
  });

  // WSTransport swallows the error object, so listen on the raw socket. It is
  // created synchronously in the transport constructor, so it exists by now.
  const ws = moo && moo.transport && moo.transport.ws;
  if (ws && ws.on) {
    ws.on("error", (e) => {
      if (token !== attemptToken) return; // a socket we already abandoned
      diag.code = (e && (e.code || e.errno)) || "EFAIL";
      diag.attempts++;
    });
    ws.on("open", () => {
      if (token !== attemptToken) return;
      diag.opened = true;
      diag.code = null;
    });
    ws.on("close", () => {
      if (token !== attemptToken) return;
      diag.opened = false;
    });
  }
  return true;
}

function startDiscovery() {
  if (discovering) return;
  discovering = true;
  diag.discovering = true;
  console.log("no answer on the known addresses; falling back to SOOD discovery");
  try {
    roon.start_discovery();
  } catch (e) {
    discovering = false;
    console.log("could not start discovery: " + e.message);
  }
}

function stopDiscovery() {
  if (!discovering) return;
  discovering = false;
  diag.discovering = false;
  try {
    roon.stop_discovery();
  } catch (e) {}
}

function tick() {
  if (core) return;

  const now = Date.now();
  if (!firstFailureAt) firstFailureAt = now;

  const live = moo && moo.transport && moo.transport.ws;
  if (live && now - attemptStartedAt < ATTEMPT_TIMEOUT) return; // still in flight
  if (live) {
    if (attemptIndex < 3 || attemptIndex % 12 === 0)
      console.log("connection attempt stalled; abandoning it and retrying");
    attemptToken++; // late events from this socket no longer count
    diag.code = "ESTALLED";
    diag.attempts++;
    diag.opened = false;
    abandon(moo);
    moo = null;
  }

  const tried = attemptDirect();
  if (!tried || now - firstFailureAt > DISCOVERY_AFTER) startDiscovery();
}

// Carry the last core's name over from a previous run so the very first
// message after a reboot can name it ("Nucleus One appears to be off").
const seeded = readCache();
if (seeded && seeded.name) diag.lastCoreName = seeded.name;

tick();
setInterval(tick, TICK_INTERVAL);

// ---- HTTP API ----

function sendJson(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, {
    "Content-Type": "application/json",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function simplifyZone(z) {
  const np = z.now_playing || null;
  const lines = np && np.three_line ? np.three_line : {};
  return {
    zone_id: z.zone_id,
    display_name: z.display_name,
    state: z.state,
    is_previous_allowed: !!z.is_previous_allowed,
    is_next_allowed: !!z.is_next_allowed,
    is_pause_allowed: !!z.is_pause_allowed,
    is_play_allowed: !!z.is_play_allowed,
    is_seek_allowed: !!z.is_seek_allowed,

    // Volume lives on outputs; expose the first controllable one so the
    // widget can show a slider. Null when the zone has no volume control.
    volume: (function () {
      const outs = z.outputs || [];
      for (let i = 0; i < outs.length; i++) {
        const v = outs[i].volume;
        if (v && v.type !== "incremental") {
          return {
            type: v.type,
            min: typeof v.min === "number" ? v.min : 0,
            max: typeof v.max === "number" ? v.max : 100,
            value: typeof v.value === "number" ? v.value : 0,
            step: v.step > 0 ? v.step : 1,
            is_muted: !!v.is_muted,
          };
        }
      }
      return null;
    })(),

    now_playing: np
      ? {
          line1: lines.line1 || "",
          line2: lines.line2 || "",
          line3: lines.line3 || "",
          length: np.length || 0,
          seek_position:
            seekPositions[z.zone_id] !== undefined
              ? seekPositions[z.zone_id]
              : np.seek_position || 0,
          image_key: np.image_key || "",
        }
      : null,
  };
}

// Turn the connection diagnostics into something worth showing a person.
// Returns null while paired -- there is nothing to explain.
function explainDisconnect() {
  if (core) return null;

  const where = diag.target ? diag.target.host : null;
  const named = diag.lastCoreName || "The Roon Core";
  const since = diag.lastPairedAt
    ? Math.round((Date.now() - diag.lastPairedAt) / 1000)
    : null;

  // The socket opened and stayed open, but the core never registered us:
  // almost always an extension awaiting approval.
  if (diag.opened && !core)
    return {
      title: "Waiting for authorization",
      detail:
        "Connected to " +
        (where || "the core") +
        ", but it has not accepted this extension. Enable \u201cOmarchy Bar\u201d in Roon \u2192 Settings \u2192 Extensions on any remote.",
      code: "EUNAUTHORIZED",
    };

  switch (diag.code) {
    case "EHOSTUNREACH":
    case "EHOSTDOWN":
      return {
        title: named + " appears to be off",
        detail:
          "Nothing on the network is answering at " +
          where +
          ". Check that the Roon Core is powered on and on the same network.",
        code: diag.code,
      };

    case "ENETUNREACH":
      return {
        title: "No network",
        detail:
          "This machine has no route to " +
          where +
          " yet. If you just booted, it should sort itself out shortly.",
        code: diag.code,
      };

    case "ECONNREFUSED":
      return {
        title: named + " is starting up",
        detail:
          where +
          " is on the network but is not serving Roon yet. This is normal for a minute or two after it powers on.",
        code: diag.code,
      };

    case "ETIMEDOUT":
    case "ESTALLED":
      return {
        title: named + " is not responding",
        detail:
          where +
          " accepted no connection. It may be asleep, or Roon may be stopped on it.",
        code: diag.code,
      };

    default:
      if (diag.discovering)
        return {
          title: "Looking for a Roon Core",
          detail:
            "The known address did not answer, so the bridge is searching the network. Nothing found yet.",
          code: "ESEARCHING",
        };
      return {
        title: "Connecting\u2026",
        detail: since
          ? "Last connected to " + named + " " + fmtAgo(since) + " ago."
          : "Reaching out to " + (where || "the Roon Core") + ".",
        code: diag.code || null,
      };
  }
}

function fmtAgo(sec) {
  if (sec < 90) return sec + "s";
  if (sec < 5400) return Math.round(sec / 60) + " min";
  return Math.round(sec / 3600) + "h";
}

function handleStatus(res) {
  const problem = explainDisconnect();
  sendJson(res, 200, {
    paired: !!core,
    core_name: core ? core.display_name : null,
    zones: zones.map(simplifyZone),
    // Present only while disconnected; the widget shows these verbatim.
    problem_title: problem ? problem.title : null,
    problem_detail: problem ? problem.detail : null,
    problem_code: problem ? problem.code : null,
    target: diag.target ? diag.target.host + ":" + diag.target.port : null,
    attempts: diag.attempts,
    discovering: diag.discovering,
    last_paired_at: diag.lastPairedAt,
  });
}

function handleControl(q, res) {
  if (!core) return sendJson(res, 503, { error: "not_paired" });
  const actions = ["play", "pause", "playpause", "stop", "next", "previous"];
  if (!q.zone || !actions.includes(q.action))
    return sendJson(res, 400, { error: "bad_request" });
  core.services.RoonApiTransport.control(q.zone, q.action, function (err) {
    if (err) return sendJson(res, 500, { error: String(err) });
    sendJson(res, 200, { ok: true });
  });
}

function handleSeek(q, res) {
  if (!core) return sendJson(res, 503, { error: "not_paired" });
  const pos = parseInt(q.pos, 10);
  if (!q.zone || isNaN(pos)) return sendJson(res, 400, { error: "bad_request" });
  core.services.RoonApiTransport.seek(q.zone, "absolute", pos, function (err) {
    if (err) return sendJson(res, 500, { error: String(err) });
    sendJson(res, 200, { ok: true });
  });
}

// Set volume on the zone's first controllable output. how: "absolute",
// "relative" (value is a delta), or "mute"/"unmute".
function handleVolume(q, res) {
  if (!core) return sendJson(res, 503, { error: "not_paired" });
  if (!q.zone) return sendJson(res, 400, { error: "bad_request" });
  const t = core.services.RoonApiTransport;
  // Find the zone's first output with a (non-incremental) volume control.
  let output = null;
  for (const z of zones) {
    if (z.zone_id !== q.zone) continue;
    for (const o of z.outputs || []) {
      if (o.volume && o.volume.type !== "incremental") { output = o; break; }
    }
    break;
  }
  if (!output) return sendJson(res, 400, { error: "no_volume_control" });

  const done = function (err) {
    if (err) return sendJson(res, 500, { error: String(err) });
    sendJson(res, 200, { ok: true });
  };
  if (q.how === "mute" || q.how === "unmute") {
    return t.mute(output, q.how, done);
  }
  const val = parseFloat(q.value);
  if ((q.how === "absolute" || q.how === "relative") && !isNaN(val)) {
    return t.change_volume(output, q.how, val, done);
  }
  sendJson(res, 400, { error: "bad_request" });
}

function handleBrowse(q, res) {
  if (!core) return sendJson(res, 503, { error: "not_paired" });

  const opts = { hierarchy: "browse" };
  if (q.zone) opts.zone_or_output_id = q.zone;
  if (q.item_key) opts.item_key = q.item_key;
  if (q.input !== undefined) opts.input = q.input;
  if (q.pop_all) opts.pop_all = true;
  if (q.pop_levels) opts.pop_levels = parseInt(q.pop_levels, 10) || 1;

  core.services.RoonApiBrowse.browse(opts, function (err, r) {
    if (err) return sendJson(res, 500, { error: String(err) });

    if (r.action === "message")
      return sendJson(res, 200, {
        action: "message",
        message: r.message || "",
        is_error: !!r.is_error,
      });

    if (r.action !== "list")
      // "none" and anything else: nothing to display; the widget re-requests
      // the current list with a bare /browse call.
      return sendJson(res, 200, { action: r.action || "none" });

    core.services.RoonApiBrowse.load(
      { hierarchy: "browse", offset: 0, count: 200 },
      function (err2, r2) {
        if (err2) return sendJson(res, 500, { error: String(err2) });
        sendJson(res, 200, {
          action: "list",
          list: {
            title: r2.list ? r2.list.title || "" : "",
            subtitle: r2.list ? r2.list.subtitle || "" : "",
            level: r2.list ? r2.list.level || 0 : 0,
            count: r2.list ? r2.list.count || 0 : 0,
          },
          items: (r2.items || []).map((i) => ({
            title: i.title || "",
            subtitle: i.subtitle || "",
            item_key: i.item_key || "",
            hint: i.hint || "",
            image_key: i.image_key || "",
            input_prompt: i.input_prompt ? i.input_prompt.prompt || "" : "",
          })),
        });
      }
    );
  });
}

function handleImage(q, res) {
  if (!core) {
    res.writeHead(503);
    return res.end();
  }
  if (!q.key) {
    res.writeHead(400);
    return res.end();
  }
  const w = parseInt(q.w, 10) || 300;
  const h = parseInt(q.h, 10) || 300;
  core.services.RoonApiImage.get_image(
    q.key,
    { scale: "fit", width: w, height: h, format: "image/jpeg" },
    function (err, contentType, body) {
      if (err || !body) {
        res.writeHead(404);
        return res.end();
      }
      res.writeHead(200, {
        "Content-Type": contentType || "image/jpeg",
        "Content-Length": body.length,
        "Cache-Control": "max-age=3600",
      });
      res.end(body);
    }
  );
}

// Binding to loopback keeps other machines out, but it is not by itself a
// boundary against the browser: any page the user visits can issue requests to
// 127.0.0.1, and a DNS-rebinding attack (attacker hostname, short TTL, second
// answer of 127.0.0.1) makes those requests same-origin, so the page can read
// the replies too -- the whole library listing and transport control. Two cheap
// header checks close that off:
//
//   Host       a rebound request still carries the attacker's hostname, never
//              127.0.0.1, so an allowlist rejects it. This is the load-bearing
//              check.
//   Origin /   browsers attach these to page-initiated requests; the widget's
//   Sec-Fetch  curl calls never carry them.
const ALLOWED_HOSTS = new Set([
  HOST + ":" + PORT,
  "localhost:" + PORT,
  "[::1]:" + PORT,
]);

function isTrustedRequest(req) {
  const h = req.headers || {};

  // Defence in depth: the listener is already loopback-only.
  const peer = req.socket && req.socket.remoteAddress;
  if (peer && !/^(127\.|::1$|::ffff:127\.)/.test(peer)) return false;

  if (!ALLOWED_HOSTS.has(String(h.host || "").toLowerCase())) return false;
  if (h.origin) return false;

  const site = h["sec-fetch-site"];
  if (site && site !== "none" && site !== "same-origin") return false;

  return true;
}

const server = http.createServer(function (req, res) {
  if (!isTrustedRequest(req)) {
    res.writeHead(403, { "Content-Type": "application/json" });
    return res.end(JSON.stringify({ error: "forbidden" }));
  }

  const u = new URL(req.url, "http://" + HOST + ":" + PORT);
  const q = Object.fromEntries(u.searchParams);
  try {
    switch (u.pathname) {
      case "/status":
        return handleStatus(res);
      case "/control":
        return handleControl(q, res);
      case "/seek":
        return handleSeek(q, res);
      case "/volume":
        return handleVolume(q, res);
      case "/browse":
        return handleBrowse(q, res);
      case "/image":
        return handleImage(q, res);
      default:
        return sendJson(res, 404, { error: "not_found" });
    }
  } catch (e) {
    return sendJson(res, 500, { error: String(e) });
  }
});

server.listen(PORT, HOST, function () {
  console.log("omarchy-roon-daemon listening on http://" + HOST + ":" + PORT);
});
