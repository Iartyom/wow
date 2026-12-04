// quest-data.mjs: builds docs/sync/quests.json for the quests in your synced quest log.
// Source: Questie's Forever database (github.com/Questie/QuestieDB, GPL-3.0), cached in tools/.questdb
// (git-ignored; fetch with `node tools/quest-data.mjs --fetch`). Only the quests in the log are written,
// so the published file stays small. Coordinates are already Forever map percentages (QuestieDB converts them).
// Usage: node tools/quest-data.mjs [--fetch]
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const CACHE = path.join(ROOT, "tools", ".questdb");
const SV = process.env.GS_SV || path.join(ROOT, "docs", "sync", "GrimoireSync.lua");   // env overrides: test runs on a copy
const OUT = process.env.GS_OUT || path.join(ROOT, "docs", "sync", "quests.json");
const RAW = "https://raw.githubusercontent.com/Questie/QuestieDB/HEAD/";
const FILES = {
  "foreverQuestDB.lua": "data/Forever/foreverQuestDB.lua", "foreverNpcDB.lua": "data/Forever/foreverNpcDB.lua",
  "foreverObjectDB.lua": "data/Forever/foreverObjectDB.lua", "foreverItemDB.lua": "data/Forever/foreverItemDB.lua",
  "conversion.json": "data/Forever/conversion.json", "xpDB-classic.lua": "support/Forever/QuestXP/xpDB-classic.lua",
  "dungeons.lua": "support/Forever/Zones/dungeons.lua"
};

// ---- tiny Lua literal parser (tables, strings, numbers, nil/true/false); never executes anything ----
// Tables with only positional values become arrays (nil -> null, 0-based); any [key]= makes an object.
function parseLua(src, i = 0){
  const ws = () => { while(i < src.length && /\s/.test(src[i])) i++; };
  function val(){
    ws(); const c = src[i];
    if(c === "{") return table();
    if(c === "'" || c === '"'){
      let s = "", q = c; i++;
      while(src[i] !== q){ if(src[i] === "\\"){ i++; const e = src[i]; s += e === "n" ? "\n" : e; } else s += src[i]; i++; }
      i++; return s;
    }
    const m = /^(-?\d+(?:\.\d+)?(?:e-?\d+)?|nil|true|false)/.exec(src.slice(i, i + 40));
    if(!m) throw new Error("Lua parse error at " + i + ": " + src.slice(i, i + 30));
    i += m[0].length;
    return m[0] === "nil" ? null : m[0] === "true" ? true : m[0] === "false" ? false : +m[0];
  }
  function table(){
    i++; const arr = []; let obj = null;
    for(;;){
      ws();
      if(src[i] === "}"){ i++; break; }
      if(src[i] === ","){ i++; continue; }
      if(src[i] === "["){ i++; const k = val(); ws(); i++; ws(); i++; const v = val(); (obj ||= {})[k] = v; continue; }
      arr.push(val());
    }
    if(obj){ arr.forEach((v, n) => { obj[n + 1] = v; }); return obj; }
    return arr;
  }
  const v = val();
  return { v, end: i };
}
// One-line entries `[id] = {...},` for the wanted ids only (the DB files keep one entity per line).
function entries(file, ids){
  const want = new Set([...ids].map(Number)), out = {};
  if(!want.size) return out;
  for(const line of fs.readFileSync(path.join(CACHE, file), "utf8").split("\n")){
    const m = /^\s*\[(\d+)\]\s*=\s*\{/.exec(line); if(!m || !want.has(+m[1])) continue;
    out[m[1]] = parseLua(line, line.indexOf("{")).v;
  }
  return out;
}

async function fetchAll(){
  fs.mkdirSync(CACHE, { recursive: true });
  for(const [name, rel] of Object.entries(FILES)){
    const r = await fetch(RAW + rel); if(!r.ok) throw new Error(`${rel}: HTTP ${r.status}`);
    fs.writeFileSync(path.join(CACHE, name), Buffer.from(await r.arrayBuffer()));
    console.log("fetched", rel);
  }
}

// Quest ids in every qlog block of the synced file (both characters).
function logQuestIds(){
  const ids = new Set(); let depth = 0, inQ = 0;
  for(const line of fs.readFileSync(SV, "utf8").split("\n")){
    if(!inQ && /^\s*\["qlog"\]\s*=\s*\{/.test(line)){ inQ = depth + 1; }
    const m = inQ && /^\s*\["id"\]\s*=\s*(\d+)/.exec(line); if(m) ids.add(+m[1]);
    depth += (line.match(/\{/g) || []).length - (line.match(/\}/g) || []).length;
    if(inQ && depth < inQ) inQ = 0;
  }
  return ids;
}

// Quest items in the synced bags/bank: Map id -> name (type "Quest" or a "Quest Item" tooltip line).
// Line walker like logQuestIds: a record opens at the block's inner depth, fields sit one level deeper.
function bagQuestItems(){
  const out = new Map(); let depth = 0, inB = 0, rec = null;
  for(const line of fs.readFileSync(SV, "utf8").split("\n")){
    const before = depth;
    depth += (line.match(/\{/g) || []).length - (line.match(/\}/g) || []).length;
    if(!inB){ if(/^\s*\["(bags|items)"\]\s*=\s*\{\s*$/.test(line)) inB = depth; continue; }
    if(depth < inB){ inB = 0; rec = null; continue; }
    if(before === inB && depth > inB && !rec){ rec = {}; continue; }
    if(!rec) continue;
    let m;
    if(before === inB + 1){
      if((m = /^\s*\["id"\]\s*=\s*(\d+)/.exec(line))) rec.id = +m[1];
      else if((m = /^\s*\["name"\]\s*=\s*"(.*)",?\s*$/.exec(line))) rec.name = m[1].replace(/\\"/g, '"');
      else if((m = /^\s*\["type"\]\s*=\s*"(.*)"/.exec(line))) rec.type = m[1];
    }
    if(/"Quest Item"/.test(line)) rec.qi = true;
    if(depth === inB){ if(rec.id && (rec.type === "Quest" || rec.qi)) out.set(rec.id, rec.name || null); rec = null; }
  }
  return out;
}
// For each quest item you carry: which quests use it (objective, source, required, reward, starts), and
// whether each is in your log or in the chain of a log quest (pre/next/child links, 3 steps either way).
// The page turns that into "destroy now / destroy if you abandon X / keep".
function bagItemUses(logIds){
  const bag = bagQuestItems(); if(!bag.size) return {};
  const all = {};
  for(const line of fs.readFileSync(path.join(CACHE, "foreverQuestDB.lua"), "utf8").split("\n")){
    const m = /^\[(\d+)\] = \{/.exec(line); if(!m) continue;
    try{ all[m[1]] = parseLua(line, line.indexOf("{")).v; }catch(e){}
  }
  const adj = {};
  const link = (a, b) => { if(!a || !b || a === b) return; (adj[a] ||= new Set()).add(+b); (adj[b] ||= new Set()).add(+a); };
  for(const [id, q] of Object.entries(all)) for(const o of [...(q[11] || []), ...(q[12] || []), ...(q[13] || []), q[21]]) link(+id, o);
  const chainOf = {};   // quest id -> the log quest whose chain it is in
  for(const l of logIds){
    let front = [l];
    for(let d = 0; d < 3; d++){
      const next = [];
      for(const a of front) for(const b of adj[a] || []) if(!logIds.has(b) && chainOf[b] == null){ chainOf[b] = l; next.push(b); }
      front = next;
    }
  }
  const its = entries("foreverItemDB.lua", new Set(bag.keys()));
  const out = {};
  for(const [iid, name] of bag){
    const uses = new Map();
    const add = (qid, how) => { if(!all[qid] || uses.has(qid)) return; uses.set(qid, { id: qid, name: all[qid][0], how,
      log: logIds.has(qid) || undefined, chain: chainOf[qid] || undefined }); };
    for(const [qid, q] of Object.entries(all)){
      const ob = (q[9] || [])[2] || [];
      if(ob.some(o => o[0] === iid)) add(+qid, "objective");
      else if(q[10] === iid) add(+qid, "source");
      else if((q[20] || []).includes(iid)) add(+qid, "required");
    }
    const it = its[iid] || [];
    for(const qid of it[4] || []) add(qid, "starts");
    for(const qid of it[5] || []) add(qid, "reward");
    out[iid] = { name: name || it[0] || null, uses: [...uses.values()].slice(0, 6) };
  }
  return out;
}


// ---- "Where to go next" (page: Chapter III) ----
// Snapshots in the synced file that carry completed-quest ids (addon 1.4.1+): [{class, race, level, qdone:Set}].
// Generic line walker over the SavedVariables layout: `["k"] = {` opens, `}` closes, `["k"] = v,` sets a field.
function doneSnapshots(){
  const stack = [{}], found = {};
  for(const line of fs.readFileSync(SV, "utf8").split("\n")){
    let m;
    if((m = /^\s*(?:\["([^"]+)"\]|\[\d+\])\s*=\s*\{\s*(\},?)?\s*$/.exec(line)) || /^\s*\{\s*$/.test(line)){
      if(!(m && m[2])) stack.push({}); continue; }
    if(/^\s*\},?(\s*--.*)?$/.test(line)){
      const o = stack.pop();
      if(o && o.qdone != null && o.class){ const f = found[o.class]; if(!f || (+o.time || 0) >= (+f.time || 0)) found[o.class] = o; }
      continue; }
    if((m = /^\s*\["(class|race|qdone)"\]\s*=\s*"(.*)",?\s*$/.exec(line)) || (m = /^\s*\["(level|time)"\]\s*=\s*(\d+),?\s*$/.exec(line))){
      const top = stack[stack.length - 1]; if(top[m[1]] === undefined) top[m[1]] = m[2]; }
  }
  return Object.values(found).map(o => ({ class: o.class, race: o.race, level: +o.level, time: +o.time || 0,
    qdone: new Set(String(o.qdone).split(",").filter(Boolean).map(Number)) }));
}
const RACE_BIT = { Human: 1, Orc: 2, Dwarf: 4, NightElf: 8, Scourge: 16, Tauren: 32, Gnome: 64, Troll: 128 };
const CLASS_BIT = { WARRIOR: 1, PALADIN: 2, HUNTER: 4, ROGUE: 8, PRIEST: 16, SHAMAN: 64, MAGE: 128, WARLOCK: 256, DRUID: 1024 };
// Every quest this character could still do: right race/class/faction, not done, not repeatable or a
// profession quest, prerequisites done or themselves still doable (so a chain's later steps count too).
// Output per class: pool = [[id, zone, questLvl, reqLvl, xp, chain(0/1), dungeon(0/1), giver, x, y]], zones = {zone:[done,total]}.
function nextPools(all, areaName, dung, xpAll, logIds){
  const snaps = doneSnapshots(); if(!snaps.length) return null;
  // Quest givers: needed for faction (an Alliance-only giver = not for you) and for the "pick up from" hint.
  const giverIds = new Set();
  for(const q of Object.values(all)) ((q[1] || [])[0] || []).forEach(n => giverIds.add(n));
  const givers = entries("foreverNpcDB.lua", giverIds);
  const spot = n => { const e = givers[n]; if(!e || !e[6]) return null;
    let best = null; for(const [a, pts] of Object.entries(e[6])) if(Array.isArray(pts) && (!best || pts.length > best[1].length)) best = [a, pts];
    return best && best[1][0] ? { map: areaName(best[0]), x: best[1][0][0], y: best[1][0][1] } : null; };
  const out = {};
  for(const sn of snaps){
    const rb = RACE_BIT[sn.race] || 0, cb = CLASS_BIT[sn.class] || 0, side = rb & 178 ? "H" : "A", done = sn.qdone;
    const ok = {};
    for(const [id, q] of Object.entries(all)){
      const races = q[5] ? q[5] % 4294967296 : 0;   // Forever adds bits above 2^32; the classic races are the low ones
      if(races && rb && !(races & rb)) continue;
      if(q[6] && cb && !(q[6] & cb)) continue;
      if((q[23] || 0) & 3) continue;                  // repeatable / needs a world event
      if(q[17]) continue;                             // profession quest
      if((q[15] || []).some(x => done.has(x))) continue;   // exclusive with one you already did
      if(q[26] && done.has(q[26])) continue;          // breadcrumb to a quest you already did
      const gs = ((q[1] || [])[0] || []);
      if(gs.length && !gs.some(n => givers[n] && String(givers[n][12] || "").includes(side))) continue;
      ok[id] = q;
    }
    // Per-zone progress: of the quests you could ever do in a zone, how many are done.
    const zoneOf = (id, q) => { const z = q[16] > 0 ? areaName(q[16]) : null;
      if(z) return { zone: dung[q[16]] ? (dung[q[16]].door && dung[q[16]].door.map) || dung[q[16]].parent || z : z, dun: !!dung[q[16]] };
      const g = ((q[1] || [])[0] || [])[0], sp = g != null && spot(g); return sp && sp.map ? { zone: sp.map, dun: false } : null; };
    const zones = {};
    for(const [id, q] of Object.entries(ok)){ const z = zoneOf(id, q); if(!z || z.dun) continue;
      const c = zones[z.zone] ||= [0, 0]; c[1]++; if(done.has(+id)) c[0]++; }
    // Reachable = prerequisites done, or reachable themselves (fixpoint; chains are short so a few passes do).
    const reach = new Set(Object.keys(ok).filter(id => !done.has(+id)).map(Number));
    const preOK = q => (q[11] || []).every(x => done.has(x) || reach.has(x)) && (!(q[12] || []).length || q[12].some(x => done.has(x) || reach.has(x)));
    for(let pass = 0; pass < 8; pass++){ let changed = false;
      for(const id of [...reach]) if(!preOK(ok[id])){ reach.delete(id); changed = true; }
      if(!changed) break; }
    const now = q => (q[11] || []).every(x => done.has(x)) && (!(q[12] || []).length || q[12].some(x => done.has(x)));
    const pool = [];
    for(const id of reach){
      const q = ok[id], lvl = q[4] > 0 ? q[4] : q[3] || 0;
      if(logIds.has(id) || lvl < sn.level - 8 || lvl > sn.level + 14) continue;   // window keeps the file small; the page re-filters by its level slider
      const z = zoneOf(id, q); if(!z) continue;
      const g = ((q[1] || [])[0] || [])[0], gn = g != null && givers[g], sp = g != null && spot(g);
      pool.push([id, z.zone, lvl, q[3] || 0, xpAll[id] || 0, now(q) ? 0 : 1, z.dun ? 1 : 0, gn ? gn[0] : null,
        sp && sp.map === z.zone ? sp.x : null, sp && sp.map === z.zone ? sp.y : null]);
    }
    out[sn.class] = { level: sn.level, pool, zones };
  }
  return out;
}

async function main(){
  if(process.argv.includes("--fetch") || !fs.existsSync(path.join(CACHE, "foreverQuestDB.lua"))) await fetchAll();
  const ids = logQuestIds();
  if(!ids.size){ console.log("No quest log in the synced file (needs addon 0.6)."); return; }

  // Area id -> zone/city name as the page knows it; dungeon areas -> {name, parent zone, entrance}.
  const area = {};
  for(const t of JSON.parse(fs.readFileSync(path.join(CACHE, "conversion.json"), "utf8")).geometry.transforms) area[t.area_id] = t.target_name;
  const dung = {};
  for(const line of fs.readFileSync(path.join(CACHE, "dungeons.lua"), "utf8").split("\n")){
    const m = /^\s*\[(\d+)\]\s*=\s*\{/.exec(line); if(!m) continue;
    // A few entries are Lua expressions (faction-dependent entrances); skip those rather than evaluate them.
    let d; try{ d = parseLua(line, line.indexOf("{")).v; }catch(e){ continue; }
    const e = d[3] && d[3][0];
    dung[m[1]] = { name: d[0], parent: area[d[2]] || null, door: e ? { map: area[e[0]] || null, x: e[1], y: e[2] } : null };
    for(const alt of d[1] || []) dung[alt] = dung[m[1]];
  }
  const areaName = a => area[a] || (dung[a] && dung[a].name) || null;
  const xpDB = {};
  for(const line of fs.readFileSync(path.join(CACHE, "xpDB-classic.lua"), "utf8").split("\n")){
    const m = /^\s*\[(\d+)\]\s*=\s*\{(\d+),\s*(\d+)\}/.exec(line); if(m) xpDB[m[1]] = +m[3];   // all quests: the zone ranking needs them too
  }

  const quests = entries("foreverQuestDB.lua", ids);
  // Collect every NPC/object/item the quests reference, then load just those.
  const npcIds = new Set(), objIds = new Set(), itemIds = new Set(), nextIds = new Set();
  for(const q of Object.values(quests)){
    const [st, fin, obj] = [q[1] || [], q[2] || [], q[9] || []];
    (st[0] || []).forEach(x => npcIds.add(x)); (st[1] || []).forEach(x => objIds.add(x));
    (fin[0] || []).forEach(x => npcIds.add(x)); (fin[1] || []).forEach(x => objIds.add(x));
    (obj[0] || []).forEach(o => npcIds.add(o[0])); (obj[1] || []).forEach(o => objIds.add(o[0]));
    (obj[2] || []).forEach(o => itemIds.add(o[0]));
    (obj[4] || []).forEach(k => (k[0] || []).forEach(x => npcIds.add(x)));
    if(q[21]) nextIds.add(q[21]);
  }
  const items = entries("foreverItemDB.lua", itemIds);
  for(const it of Object.values(items)){ (it[1] || []).slice(0, 12).forEach(x => npcIds.add(x)); (it[2] || []).slice(0, 12).forEach(x => objIds.add(x)); }
  // Objective items with no source of their own are often bound from parts ("Shredder Operating Manual -
  // Chapter 1" from "... - Page 1" to "Page 4"). Borrow the drops of every "<same base> - ..." item.
  // partsOf[itemId] = {via: base name, drops: {npcId: number of parts it drops}}.
  const partsOf = {};
  const noSrc = Object.entries(items).filter(([, it]) => !(it[1] || []).length && !(it[2] || []).length && / - /.test(it[0] || ""));
  if(noSrc.length){
    const base = Object.fromEntries(noSrc.map(([id, it]) => [id, it[0].split(" - ")[0]]));
    for(const line of fs.readFileSync(path.join(CACHE, "foreverItemDB.lua"), "utf8").split("\n")){
      const m = /^\[(\d+)\] = \{'((?:[^'\\]|\\.)*)'/.exec(line); if(!m || base[m[1]]) continue;
      const name = m[2].replace(/\\'/g, "'");
      for(const [id, b] of Object.entries(base)){
        if(!name.startsWith(b + " - ")) continue;
        const it = parseLua(line, line.indexOf("{")).v;
        const pa = partsOf[id] ||= { via: b, drops: {}, parts: [] };
        if(!pa.parts.includes(name.slice(b.length + 3))) pa.parts.push(name.slice(b.length + 3));
        for(const n of it[1] || []) pa.drops[n] = (pa.drops[n] || 0) + 1;
      }
    }
    for(const pa of Object.values(partsOf)) Object.keys(pa.drops).forEach(n => npcIds.add(+n));
  }
  const npcs = entries("foreverNpcDB.lua", npcIds), objs = entries("foreverObjectDB.lua", objIds);
  const nextQ = entries("foreverQuestDB.lua", nextIds);

  // Spawns {areaId: [[x,y],...]} -> where to go. Picks the area with most spawns; dungeon areas report the dungeon.
  function place(spawns){
    if(!spawns || typeof spawns !== "object") return null;
    // Open-world spawns win; dungeon spawns are stored as (-1,-1), so a dungeon is only the fallback.
    let best = null, n = 0, dun = null;
    for(const [a, pts] of Object.entries(spawns)){
      if(!Array.isArray(pts)) continue;
      if(dung[a]){ dun = dun || a; continue; }
      const ok = pts.filter(p => p && p[0] >= 0).length;
      if(ok > n){ best = a; n = ok; }
    }
    if(!best && dun) return { map: dung[dun].name, dungeon: dung[dun].name, door: dung[dun].door, pts: [] };
    if(!best) return null;
    const pts = spawns[best].filter(p => p && p[0] >= 0);
    if(dung[best]) return { map: dung[best].name, dungeon: dung[best].name, door: dung[best].door, pts: [] };
    const name = areaName(best); if(!name) return null;
    return { map: name, pts };
  }
  // Densest spot: the point with most neighbours within 6 map-% units, averaged with them. "Go here" pin.
  function centre(pts){
    if(!pts.length) return null;
    let bi = 0, bn = -1;
    pts.forEach((p, k) => { const c = pts.filter(q => Math.hypot(q[0] - p[0], q[1] - p[1]) < 6).length; if(c > bn){ bn = c; bi = k; } });
    const near = pts.filter(q => Math.hypot(q[0] - pts[bi][0], q[1] - pts[bi][1]) < 6);
    const r = v => Math.round(v * 10) / 10;
    return [r(near.reduce((s, q) => s + q[0], 0) / near.length), r(near.reduce((s, q) => s + q[1], 0) / near.length)];
  }
  const thin = (pts, max) => { const step = Math.max(1, Math.ceil(pts.length / max)); return pts.filter((_, k) => k % step === 0).map(p => [Math.round(p[0] * 10) / 10, Math.round(p[1] * 10) / 10]); };
  const RANK = { 1: "elite", 2: "rare elite", 3: "boss", 4: "rare" };
  const who = (kind, id) => {
    const e = kind === "npc" ? npcs[id] : objs[id]; if(!e) return null;
    const p = place(kind === "npc" ? e[6] : e[3]);
    const c = p && p.pts.length ? centre(p.pts) : null;
    return { kind, id, name: e[0], title: kind === "npc" ? e[13] || null : null, map: p && p.map, dungeon: p && p.dungeon || null,
             door: p && p.door || null, x: c && c[0], y: c && c[1], lvl: kind === "npc" ? [e[3], e[4]] : null, rank: kind === "npc" ? RANK[e[5]] || null : null };
  };
  // One objective target (mob or object) with its spawn dots, thinned to keep the JSON small.
  const target = (kind, id) => {
    const e = kind === "npc" ? npcs[id] : objs[id]; if(!e) return null;
    const p = place(kind === "npc" ? e[6] : e[3]); const base = who(kind, id);
    return { ...base, pts: p ? thin(p.pts, 40) : [] };
  };

  const out = {};
  for(const [id, q] of Object.entries(quests)){
    const st = q[1] || [], fin = q[2] || [], ob = q[9] || [];
    const objectives = [];
    for(const o of ob[0] || []) objectives.push({ type: "kill", text: o[1] || null, targets: [target("npc", o[0])].filter(Boolean) });
    for(const o of ob[1] || []) objectives.push({ type: "object", text: o[1] || null, targets: [target("obj", o[0])].filter(Boolean) });
    for(const o of ob[2] || []){
      const it = items[o[0]] || [];
      let from = [...(it[1] || []).slice(0, 6).map(n => target("npc", n)), ...(it[2] || []).slice(0, 6).map(n => target("obj", n))].filter(Boolean);
      const pa = !from.length && partsOf[o[0]];
      if(pa){
        // Part droppers: in the quest's zone first, then the ones dropping the most parts, then the most
        // common (most spawns: farmable mobs beat a named rare); keep 6.
        const qz = q[16] > 0 ? areaName(q[16]) : null;
        from = Object.entries(pa.drops).map(([n, c]) => ({ t: target("npc", +n), c })).filter(x => x.t && x.t.map && !npcs[x.t.id][12])   // [12] friendlyToFaction: guards/peons aren't farm targets
          .sort((a, b) => ((b.t.map === qz) - (a.t.map === qz)) || b.c - a.c || b.t.pts.length - a.t.pts.length).slice(0, 6).map(x => x.t);
      }
      objectives.push({ type: "item", item: it[0] || null, itemId: o[0], text: o[1] || null, targets: from, ...(pa ? { via: pa.via, parts: pa.parts } : {}) });
    }
    for(const k of ob[4] || []) objectives.push({ type: "kill", text: k[2] || null, targets: (k[0] || []).slice(0, 4).map(n => target("npc", n)).filter(Boolean) });
    // triggerEnd = "go to this place" objectives: {text, {[area] = {{x,y}}}}
    if(q[8] && q[8][1]){ const p = place(q[8][1]); if(p) objectives.push({ type: "explore", text: q[8][0], targets: [{ kind: "spot", name: q[8][0], map: p.map, pts: thin(p.pts, 5), x: p.pts[0] && p.pts[0][0], y: p.pts[0] && p.pts[0][1] }] }); }
    const ender = (fin[0] || [])[0] != null ? who("npc", fin[0][0]) : (fin[1] || [])[0] != null ? who("obj", fin[1][0]) : null;
    const starter = (st[0] || [])[0] != null ? who("npc", st[0][0]) : (st[1] || [])[0] != null ? who("obj", st[1][0]) : null;
    const zs = q[16];
    out[id] = {
      name: q[0], lvl: q[4], req: q[3], xp: xpDB[id] || null, text: (q[7] || []).filter(Boolean).join(" ") || null,
      zone: zs > 0 ? areaName(zs) : null, dungeon: zs > 0 && dung[zs] ? dung[zs].name : null,
      start: starter, end: ender, objectives,
      next: q[21] && nextQ[q[21]] ? { id: q[21], name: nextQ[q[21]][0] } : null
    };
  }
  const allQ = {};
  for(const line of fs.readFileSync(path.join(CACHE, "foreverQuestDB.lua"), "utf8").split("\n")){
    const m = /^\[(\d+)\] = \{/.exec(line); if(!m) continue;
    try{ allQ[m[1]] = parseLua(line, line.indexOf("{")).v; }catch(e){}
  }
  const json = JSON.stringify({ built: Math.floor(Date.now() / 1000), source: "QuestieDB Forever (GPL-3.0)", quests: out, bagItems: bagItemUses(ids),
    next: nextPools(allQ, areaName, dung, xpDB, ids) });
  const prev = fs.existsSync(OUT) ? fs.readFileSync(OUT, "utf8") : "";
  // Same quests, same data: don't touch the file (keeps sync commits quiet).
  if(prev && prev.replace(/"built":\d+,/, "") === json.replace(/"built":\d+,/, "")){ console.log("quests.json unchanged"); return; }
  fs.writeFileSync(OUT, json);
  console.log(`quests.json: ${Object.keys(out).length}/${ids.size} quests found, ${(json.length / 1024).toFixed(0)} KB`);
}
main().catch(e => { console.error(e.message); process.exit(1); });
