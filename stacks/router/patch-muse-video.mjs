import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";

const CHECK_ONLY = process.argv.includes("--check-only");

function patchExact(file, replacements) {
  let content = fs.readFileSync(file, "utf8");
  for (const [oldStr, newStr] of replacements) {
    const count = content.split(oldStr).length - 1;
    if (count !== 1) {
      throw new Error(`${file}: expected 1 match for ${JSON.stringify(oldStr.slice(0, 120))}, got ${count}`);
    }
    content = content.replace(oldStr, newStr);
  }
  if (CHECK_ONLY) {
    console.log(`CHECK_OK: ${file} (${replacements.length} patterns)`);
    return;
  }
  fs.writeFileSync(file, content, "utf8");
  execFileSync(process.execPath, ["--check", file], { stdio: "inherit" });
  console.log(`PATCHED_OK: ${file}`);
}

// 1. Raise Node.js HTTP server requestTimeout from default 300s to 1800s (30m)
patchExact("/app/custom-server.js", [[
  "const server = origCreate(...rest, wrapped);",
  "const server = origCreate(...rest, wrapped);\n  server.requestTimeout = 1800000;\n  server.headersTimeout = 60000;",
]]);

// 2. Raise browserPool idle/context TTL in open-sse source
patchExact("/app/open-sse/services/browserPool.js", [
  ["const POOL_IDLE_TIMEOUT_MS = 5 * 60 * 1000;", "const POOL_IDLE_TIMEOUT_MS = 30 * 60 * 1000;"],
  ["const CONTEXT_TTL_MS = 10 * 60 * 1000;", "const CONTEXT_TTL_MS = 30 * 60 * 1000;"],
]);

// 3. Support muse.ai poster-thumbnail video card (click wrapper to mount <video> in lightbox) in open-sse source
patchExact("/app/open-sse/executors/muse-web/dom.js", [[
  `  const atts = [...document.querySelectorAll(\${q(ATTACHMENT)})].map(a => {
    const v = a.querySelector(\x27video\x27), i = a.querySelector(\x27img\x27);
    const m = v || i;
    return {
      tid: a.getAttribute(\x27data-testid\x27) || \x27\x27,
      kind: v ? \x27video\x27 : (i ? \x27image\x27 : \x27unknown\x27),
      src: m ? (m.currentSrc || m.src || \x27\x27) : \x27\x27,
      w: m ? (m.videoWidth || m.naturalWidth || 0) : 0,
      h: m ? (m.videoHeight || m.naturalHeight || 0) : 0,
    };
  });`,
  `  const lv = [...document.querySelectorAll(\x27[data-testid="media-edit-composer"] video, [role="dialog"] video\x27)].find(x => (x.currentSrc || x.src || \x27\x27) && !String(x.currentSrc || x.src).includes(\x27/videos/avatars/\x27));
  const atts = [...document.querySelectorAll(\${q(ATTACHMENT)})].map(a => {
    const tid = a.getAttribute(\x27data-testid\x27) || \x27\x27;
    const v = a.querySelector(\x27video\x27) || (tid.includes(\x27video\x27) ? lv : null);
    const i = a.querySelector(\x27img\x27);
    const m = v || i;
    return {
      tid,
      kind: v ? \x27video\x27 : (i ? \x27image\x27 : \x27unknown\x27),
      src: m ? (m.currentSrc || m.src || \x27\x27) : \x27\x27,
      w: m ? (m.videoWidth || m.naturalWidth || 0) : 0,
      h: m ? (m.videoHeight || m.naturalHeight || 0) : 0,
    };
  });`,
]]);

patchExact("/app/open-sse/executors/muse-web.js", [
  [
    "  let busy = false;\n  let elapsed = 0;",
    "  let busy = false;\n  let elapsed = 0;\n  let lastVideoOpenAt = 0;",
  ],
  [
    "    const fresh = newAtts.filter((a) => a.src && a.kind === kind);\n    if (fresh.length) return fresh[fresh.length - 1];",
    `    const fresh = newAtts.filter((a) => a.src && a.kind === kind);
    if (fresh.length) return fresh[fresh.length - 1];
    if (kind === "video" && !st.generating && newAtts.some((a) => (a.tid || "").includes("video") && a.src) && Date.now() - lastVideoOpenAt >= 5000) {
      lastVideoOpenAt = Date.now();
      await page.evaluate(() => {
        const els = document.querySelectorAll(\x27[data-testid="hatch-chat-attachment-presentation-video"] [data-hatch-video-wrapper], [data-testid="hatch-chat-attachment-presentation-video"] [role="button"]\x27);
        els[els.length - 1]?.click();
      }).catch(() => {});
      textDoneAt = null;
      continue;
    }`,
  ],
]);

// 4. Apply same browserPool + muse-web video lightbox patches to compiled Next.js server chunks
const chunkDir = "/app/.next/server/chunks";
const hits = [];
for (const name of fs.readdirSync(chunkDir)) {
  if (!name.endsWith(".js")) continue;
  const full = path.join(chunkDir, name);
  const txt = fs.readFileSync(full, "utf8");
  if (txt.includes("idle-timeout") && txt.includes("Evicted stale context") && txt.includes("hatch-chat-attachment-presentation-")) {
    hits.push(full);
  }
}
if (hits.length !== 1) {
  throw new Error(`Expected 1 Next.js browserPool+muse chunk, found ${hits.length}: ${hits.join(", ")}`);
}
patchExact(hits[0], [
  ["B(\"idle-timeout\")},3e5)", "B(\"idle-timeout\")},18e5)"],
  ["a-c.lastUsed>6e5", "a-c.lastUsed>18e5"],
  [
    `  const atts = [...document.querySelectorAll(\${C(\x27[data-testid^="hatch-chat-attachment-presentation-"]\x27)})].map(a => {
    const v = a.querySelector(\x27video\x27), i = a.querySelector(\x27img\x27);
    const m = v || i;
    return {
      tid: a.getAttribute(\x27data-testid\x27) || \x27\x27,
      kind: v ? \x27video\x27 : (i ? \x27image\x27 : \x27unknown\x27),
      src: m ? (m.currentSrc || m.src || \x27\x27) : \x27\x27,
      w: m ? (m.videoWidth || m.naturalWidth || 0) : 0,
      h: m ? (m.videoHeight || m.naturalHeight || 0) : 0,
    };
  });`,
    `  const lv = [...document.querySelectorAll(\x27[data-testid="media-edit-composer"] video, [role="dialog"] video\x27)].find(x => (x.currentSrc || x.src || \x27\x27) && !String(x.currentSrc || x.src).includes(\x27/videos/avatars/\x27));
  const atts = [...document.querySelectorAll(\${C(\x27[data-testid^="hatch-chat-attachment-presentation-"]\x27)})].map(a => {
    const tid = a.getAttribute(\x27data-testid\x27) || \x27\x27;
    const v = a.querySelector(\x27video\x27) || (tid.includes(\x27video\x27) ? lv : null);
    const i = a.querySelector(\x27img\x27);
    const m = v || i;
    return {
      tid,
      kind: v ? \x27video\x27 : (i ? \x27image\x27 : \x27unknown\x27),
      src: m ? (m.currentSrc || m.src || \x27\x27) : \x27\x27,
      w: m ? (m.videoWidth || m.naturalWidth || 0) : 0,
      h: m ? (m.videoHeight || m.naturalHeight || 0) : 0,
    };
  });`,
  ],
  [
    "let g=(b.attachments||[]).length,h=b.agentCount||0,i=J[c]??8e3,j=Date.now(),k=null,l=!1,m=!1,n=!1,o=0;",
    "let g=(b.attachments||[]).length,h=b.agentCount||0,i=J[c]??8e3,j=Date.now(),k=null,l=!1,m=!1,n=!1,o=0,_vo=0;",
  ],
  [
    "let d=(b.attachments||[]).slice(g),j=d.filter(a=>a.src&&a.kind===c);if(j.length)return j[j.length-1];",
    `let d=(b.attachments||[]).slice(g),j=d.filter(a=>a.src&&a.kind===c);if(j.length)return j[j.length-1];if("video"===c&&!b.generating&&d.some(a=>(a.tid||"").includes("video")&&a.src)&&Date.now()-_vo>=5e3){_vo=Date.now(),await a.evaluate(()=>{let a=document.querySelectorAll(\x27[data-testid="hatch-chat-attachment-presentation-video"] [data-hatch-video-wrapper], [data-testid="hatch-chat-attachment-presentation-video"] [role="button"]\x27);a[a.length-1]?.click()}).catch(()=>{}),k=null;continue}`,
  ],
]);
