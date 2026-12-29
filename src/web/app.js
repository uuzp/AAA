"use strict";
const $ = (s) => document.querySelector(s);
const icons = {
  layout:
    '<rect x="3" y="3" width="7" height="7" rx="1.6"/><rect x="14" y="3" width="7" height="7" rx="1.6"/><rect x="3" y="14" width="7" height="7" rx="1.6"/><rect x="14" y="14" width="7" height="7" rx="1.6"/>',
  history: '<path d="M3 11a9 9 0 1 1 2 7M3 5v6h6m3-4v5l3 2"/>',
  settings:
    '<circle cx="12" cy="12" r="3"/><path d="m10 3 4 0 .7 2a8 8 0 0 1 2.2 1.3l2-.4 2 3.5-1.4 1.6a10 10 0 0 1 0 2l1.4 1.6-2 3.5-2-.4a8 8 0 0 1-2.2 1.3L14 21h-4l-.7-2a8 8 0 0 1-2.2-1.3l-2 .4-2-3.5L4.5 13a10 10 0 0 1 0-2L3.1 9.4l2-3.5 2 .4A8 8 0 0 1 9.3 5Z"/>',
  folder:
    '<path d="M3 7a2 2 0 0 1 2-2h5l2 2h7a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2Z"/><path d="M3 10h18"/>',
  scan: '<path d="M8 3H5a2 2 0 0 0-2 2v3m13-5h3a2 2 0 0 1 2 2v3M3 16v3a2 2 0 0 0 2 2h3m13-5v3a2 2 0 0 1-2 2h-3M3 12h18"/>',
  down: '<path d="m6 9 6 6 6-6"/>',
  right: '<path d="m9 6 6 6-6 6"/>',
  arrow: '<path d="M3 12h18m-6-6 6 6-6 6"/>',
  up: '<path d="M12 21V3m-6 6 6-6 6 6"/>',
  search: '<circle cx="10.5" cy="10.5" r="7"/><path d="m16 16 5 5"/>',
  refresh: '<path d="M20 10a8 8 0 0 0-14-4L3 9m0-6v6h6m-5 5a8 8 0 0 0 14 4l3-3m0 6v-6h-6"/>',
  swap: '<path d="M3 8h17l-4-4M21 16H4l4 4"/>',
  check: '<path d="m4 12 5 5L20 6"/>',
  external: '<path d="M14 4h6v6m0-6L10 14m0-9H6a2 2 0 0 0-2 2v11a2 2 0 0 0 2 2h11a2 2 0 0 0 2-2v-4"/>',
  video: '<rect x="3" y="4" width="18" height="16" rx="3"/><path d="m10 9 5 3-5 3Z"/>',
  sub: '<rect x="2" y="5" width="20" height="14" rx="3"/><path d="M6 11h5m3 0h4M6 15h2m3 0h7"/>',
  info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v5m0-9v.5"/>',
  alert: '<path d="M10.3 4a2 2 0 0 1 3.4 0l8.2 14a2 2 0 0 1-1.8 3H3.9a2 2 0 0 1-1.8-3ZM12 9v4m0 3v.3"/>',
  link: '<path d="m9 15 6-6m-4-2 2-2a4.2 4.2 0 1 1 6 6l-2 2m-4 4-2 2a4.2 4.2 0 1 1-6-6l2-2"/>',
  export: '<path d="M12 3v12m-5-5 5 5 5-5M4 15v4a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-4"/>',
  import: '<path d="M12 15V3m5 5-5-5-5 5m-3 7v4a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-4"/>',
  close: '<path d="m6 6 12 12M18 6 6 18"/>',
  play: '<path d="M6 4v16l14-8Z"/>',
  clear: '<path d="M4 7h16m-11 0V4h6v3m-9 0 1 13h10l1-13m-8 4v5m4-5v5"/>',
  box: '<path d="m3 7 9-4 9 4v10l-9 4-9-4Zm0 0 9 4 9-4m-9 4v10"/>',
};
const icon = (name, cls = "") =>
  '<svg aria-hidden="true" viewBox="0 0 24 24" class="ico ' + cls + '">' + (icons[name] || "") + "</svg>";
document.querySelectorAll("[data-icon]").forEach((el) => (el.outerHTML = icon(el.dataset.icon)));
const html = (v) =>
  String(v ?? "").replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
  );
const btn = (id, label, ic = "", type = "") =>
  '<button class="btn ' + type + '" id="' + id + '">' + (ic ? icon(ic) : "") + html(label) + "</button>";
const badge = (label, type = "") => '<span class="label ' + type + '">' + html(label) + "</span>";
const empty = (title, text = "", ic = "box") =>
  '<div class="empty">' + icon(ic) + "<strong>" + html(title) + "</strong><span>" + html(text) + "</span></div>";
const field = (id, label, value = "", more = "") =>
  "<label>" +
  html(label) +
  '<div class="line"><input class="field" id="' +
  id +
  '" value="' +
  html(value) +
  '" autocomplete="off">' +
  more +
  "</div></label>";
const check = (id, label, on, disabled = false) =>
  '<label><input type="checkbox" class="check" id="' +
  id +
  '" ' +
  (on ? "checked " : "") +
  (disabled ? "disabled" : "") +
  ">" +
  html(label) +
  "</label>";
const baseName = (s) => s.split(/[\\/]/).pop();
// 预览总是使用 /。在 Unix 上，文件名中的反斜杠是普通字符。
const norm = (s) => (info.sep === "\\" ? s.replace(/\\/g, "/") : s);
const isSub = (f) => /\.(ass|srt|ssa|sub|idx|vtt)$/i.test(f.src);
const pad = (n) => String(n).padStart(2, "0");
const episodeLabel = (n, special) => (n == null ? "原名" : (special ? "SP" : "E") + pad(n));
const now = () => new Date().toLocaleString("zh-CN", { hour12: false });
const dialog = $("#dialog");
let info,
  prefs,
  plan,
  batch = false,
  active = 0,
  tab = "all",
  scope = "全部",
  rules = Object.create(null),
  selected = new Set(),
  stale = false,
  running = false,
  timer,
  historyOpen = false;
const cards = new Map(),
  demoLibrary = demoPreview().items;
function load(k, def) {
  try {
    return JSON.parse(localStorage.getItem("aaa." + info.profile + "." + k)) ?? def;
  } catch {
    return def;
  }
}
function save(k, v) {
  try {
    localStorage.setItem("aaa." + info.profile + "." + k, JSON.stringify(v));
  } catch {}
}
let records = [];
function record(label, description) {
  records.unshift({ label, description, time: now() });
  records = records.slice(0, 60);
  save("records", records);
}
function toast(text, error = false) {
  clearTimeout(timer);
  const t = $("#toast");
  t.textContent = text;
  t.className = error ? "bad" : "";
  t.hidden = false;
  timer = setTimeout(() => (t.hidden = true), error ? 6200 : 3300);
}
const errors = {
  InvalidPathConfiguration: "输入与输出目录必须分开，且不能互相嵌套。",
  FileNotFound: "目录或文件不存在，请检查源目录。",
  NotDir: "路径不是目录。",
  AccessDenied: "没有权限，请检查目录访问权限。",
  PermissionDenied: "当前进程没有所需的读写权限。",
  InvalidOutputPath: "目标路径异常，可能存在同名文件或目录链接。",
  NameTooLong: "目标路径或文件名过长，请缩短目录或文件名后重新扫描。",
  Timeout: "请求超时，请稍后重试，或使用离线缓存。",
  SourceChanged: "源文件已变化，已停止整理，请重新扫描。",
  ConfigurationChanged: "本机服务的配置已更换，请刷新页面后重新核对目录。",
  StalePreview: "预览已失效，可能已在另一个页面重新扫描，请刷新预览。",
  InvalidSelection: "选择无效，请重新扫描。",
  UnknownOverrideFile: "纠错规则中的源文件已不存在或不属于此季。",
  UnknownOverrideItem: "纠错规则中的条目不在当前目录。",
  ManualEpisodeNotFound: "指定集号不存在，请检查正片或特典的集号。",
  DuplicateManualVideo: "两个视频不能指定为同一集，请先还原其中一个。",
  DuplicateManualSubtitle: "手动选择的字幕文件发生重名。",
  MissingEpisodeMetadata: "没有匹配的剧集信息，无法指定集号。",
  OfflineSubjectNotCached: "本地没有这个条目的缓存，请切换到联网模式。",
  Offline: "服务以离线模式启动，无法联网搜索。",
  InvalidCacheFile: "缓存文件无法解析，原文件已保留。",
  ApiError: "Bangumi 暂时无法响应，请稍后重试。",
  SubjectNotAnime: "该 Bangumi 条目不是动画。",
  InvalidRequest: "请求参数无效。",
  InvalidOverridePath: "纠错规则中含有无效的相对路径。",
  DuplicateOverride: "纠错规则中有重复条目或文件路径，请检查斜杠和反斜杠。",
  EmptyOverride: "每条纠错规则需要指定番剧 ID 或文件集号。",
  InvalidEpisodeNumber: "集号必须是有效的非负数字。",
  InvalidSubjectId: "番剧 ID 应为正整数。",
  StreamTooLong: "数据太大，无法导入。",
  NoSpaceLeft: "磁盘剩余空间不足。",
};
async function request(route, data) {
  let response;
  try {
    response = await fetch(
      "/api/" + route,
      data === undefined
        ? {}
        : {
            method: "POST",
            headers: { "Content-Type": "application/json", "X-AAA": "1" },
            body: JSON.stringify(data),
          },
    );
  } catch {
    service(false);
    throw Error("无法连接本机服务，请检查 AAA 是否仍在运行。");
  }
  service(true);
  const r = await response.json();
  if (!response.ok) {
    const e = Error(
      (errors[r.error] || "操作失败：" + r.error) +
        (r.linked || r.copied ? " 已写入 " + (r.linked + r.copied) + " 个文件，请重新扫描。" : ""),
    );
    e.code = r.error;
    throw e;
  }
  return r;
}
function service(on) {
  const el = $("#service");
  el.classList.toggle("down", !on);
  el.innerHTML = "<b></b>" + (on ? "本机服务在线" : "服务未连接");
}
async function wait(message, action) {
  if (running) return;
  running = true;
  $("header").inert = $("main").inert = true;
  $("#busyText").textContent = message;
  $("#busy").hidden = false;
  try {
    return await action();
  } catch (e) {
    if (["StalePreview", "SourceChanged", "ConfigurationChanged"].includes(e.code)) stale = true;
    toast(e.message, true);
    record("操作失败", e.message);
    if (plan) renderDetail();
  } finally {
    $("#busy").hidden = true;
    $("header").inert = $("main").inert = false;
    running = false;
  }
}
function openDialog(title, content, footer = "", init) {
  dialog.innerHTML =
    '<div class="dialoghead"><h2>' +
    html(title) +
    '</h2><div class="grow"></div><button class="iconbtn" id="dismiss" aria-label="关闭">' +
    icon("close") +
    '</button></div><div class="dialogbody">' +
    content +
    '<div id="dialogError" class="error" hidden></div></div>' +
    (footer ? '<div class="dialogfoot">' + footer + "</div>" : "");
  $("#dismiss").onclick = () => dialog.close();
  if ($("#cancel")) $("#cancel").onclick = () => dialog.close();
  if (!dialog.open) dialog.showModal();
  init?.();
}
function dialogError(message) {
  const el = $("#dialogError");
  if (el) {
    el.textContent = message;
    el.hidden = false;
  }
}
dialog.addEventListener("click", (e) => {
  if (e.target === dialog) {
    const b = dialog.getBoundingClientRect();
    if (e.clientX < b.left || e.clientX > b.right || e.clientY < b.top || e.clientY > b.bottom) dialog.close();
  }
});
function cover(item) {
  return (
    '<div class="cover">' +
    html(item.title?.[0] || "番") +
    (item.cover && !info.offline && !plan?.offline
      ? '<img alt="" referrerpolicy="no-referrer" src="' + html(item.cover) + '">'
      : "") +
    "</div>"
  );
}
document.addEventListener(
  "error",
  (e) => {
    if (e.target.tagName === "IMG") e.target.remove();
  },
  true,
);
function showDashboard() {
  historyOpen = false;
  $("#activity").hidden = true;
  $("#dashboard").hidden = false;
  $("#history").classList.remove("on");
  $("#work").classList.add("on");
}
function setPlan(next, edited = false) {
  const prior = plan?.items[active]?.key;
  const keep = edited && prior;
  // 集号修改会重排文件。只保留原来勾选的源文件，避免把新出现的文件一起写入。
  const checked = new Set();
  if (keep)
    for (const item of plan.items)
      for (const f of item.files)
        if (selected.has(f.index)) checked.add(JSON.stringify([item.key, f.src]));
  plan = next;
  stale = false;
  active = keep
    ? Math.max(
        0,
        plan.items.findIndex((i) => i.key === prior),
      )
    : 0;
  if (!keep) {
    $("#query").value = "";
    scope = "全部";
    tab = "all";
    batch = false;
  }
  selected = new Set();
  for (const item of next.items)
    for (const f of item.files)
      if (item.subject_id && f.status === "planned" && (!keep || checked.has(JSON.stringify([item.key, f.src]))))
        selected.add(f.index);
  showDashboard();
  render();
}
function example() {
  rules = Object.create(null);
  setPlan({ ...demoPreview(), offline: prefs.offline });
}
function choose(index) {
  if (!plan?.items[index]) return;
  active = index;
  tab = "all";
  renderList();
  renderDetail();
}
function render() {
  $("#mode").innerHTML = plan.demo
    ? '<span class="hint">示例库</span>'
    : plan.offline
      ? '<span class="hint">离线模式</span>'
      : "";
  $("#paths").innerHTML = plan.demo
    ? "当前为示例数据，设置目录后可整理本地番剧。"
    : icon("folder") +
      '<span class="nowrap" title="' +
      html(prefs.base) +
      '">' +
      html(prefs.base || "未设置输入目录") +
      "</span>" +
      icon("arrow") +
      '<span class="nowrap" title="' +
      html(prefs.anime) +
      '">' +
      html(prefs.anime || "未设置输出目录") +
      "</span>";
  $("#scan span").textContent = plan.demo ? "扫描媒体库" : prefs.offline ? "离线扫描" : "重新扫描";
  renderList();
  renderDetail();
}
function renderList() {
  const root = $("#items"),
    query = $("#query").value.trim().toLowerCase();
  const list = plan.items
    .map((v, i) => ({ v, i }))
    .filter(
      ({ v }) =>
        (scope === "全部" ||
          (scope === "有缺集" && v.missing.length) ||
          (scope === "待匹配" && !v.subject_id) ||
          (scope === "已完整" && v.episodes.some((ep) => !ep.special) && !v.missing.length)) &&
        [v.title, v.original, v.key, v.subject_id].join(" ").toLowerCase().includes(query),
    );
  $("#itemCount").textContent = list.length;
  $("#scope").innerHTML = scope + icon("down");
  root.innerHTML =
    list
      .map(({ v, i }) => {
        const total = v.episodes.filter((ep) => !ep.special).length;
        const have = total - v.missing.length,
          done = total && have === total;
        return (
          '<button data-show="' +
          i +
          '" aria-pressed="' +
          (i === active) +
          '" class="show ' +
          (i === active ? "active" : "") +
          '">' +
          cover(v) +
          '<div class="body"><h3 class="nowrap" title="' +
          html(v.title) +
          '">' +
          html(v.title) +
          '</h3><div class="details"><span>' +
          (total ? have + " / " + total + " 集" : v.files.length + " 个文件") +
          '</span><span class="' +
          (done ? "good" : "warning") +
          '">' +
          (!v.subject_id ? "待匹配" : done ? "已完整" : total ? "缺 " + v.missing.length + " 集" : "未核对") +
          '</span></div><div class="track ' +
          (done ? "done" : "") +
          '"><b style="width:' +
          (total ? Math.max(0, have / total) * 100 : 0) +
          '%"></b></div></div>' +
          icon("right", "asideArrow") +
          "</button>"
        );
      })
      .join("") ||
    empty("没有找到番剧", plan.items.length ? "试试其他名称或筛选条件" : "请确认输入目录下有番剧子目录", "search");
}
$("#items").onclick = (e) => {
  const el = e.target.closest("[data-show]");
  if (el) choose(Number(el.dataset.show));
};
$("#query").oninput = () => {
  if (plan) renderList();
};
$("#scope").onclick = () => {
  if ($(".popup")) return $(".popup").remove();
  const el = document.createElement("div");
  el.className = "popup";
  el.innerHTML = ["全部", "有缺集", "已完整", "待匹配"]
    .map((s) => '<button data-scope="' + s + '">' + s + (scope === s ? icon("check") : "") + "</button>")
    .join("");
  el.onclick = (e) => {
    const b = e.target.closest("button");
    if (b) {
      scope = b.dataset.scope;
      el.remove();
      renderList();
    }
  };
  $("#scope").parentElement.append(el);
};
function ranges(nums) {
  const parts = [];
  for (let i = 0; i < nums.length; i++) {
    const n = nums[i];
    if (Number.isInteger(n)) while (i + 1 < nums.length && nums[i + 1] === nums[i] + 1) i++;
    parts.push("E" + pad(n) + (nums[i] !== n ? "–E" + pad(nums[i]) : ""));
  }
  return parts.join("、");
}
function homeCard(v) {
  const poster =
    v.cover && !info.offline && !plan.offline
      ? '<img alt="" referrerpolicy="no-referrer" class="heroArt" src="' + html(v.cover) + '">'
      : "";
  const total = v.episodes.filter((ep) => !ep.special).length;
  const tags = [
    v.platform !== "Unknown" && v.platform,
    v.date?.slice(0, 4),
    total ? "全 " + total + " 集" : null,
  ].filter(Boolean);
  const source =
    {
      manual: "手动指定",
      cache: "缓存匹配",
      unresolved: "待匹配",
      api: "已匹配",
      api_llm_override: "辅助匹配",
      llm_fallback: "辅助匹配",
    }[v.source] || "已匹配";
  return (
    '<div class="hero">' +
    poster +
    '<div class="wash"></div>' +
    cover(v) +
    '<div class="heroInfo"><div class="line"><h2 class="nowrap" title="' +
    html(v.title) +
    '">' +
    html(v.title) +
    "</h2>" +
    badge(source, v.subject_id ? "" : "warn") +
    '</div><div class="original nowrap" title="' +
    html(v.input) +
    '">' +
    html(v.original && v.original !== v.title ? v.original : v.input) +
    '</div><div class="meta">' +
    tags.map((s) => "<span>" + html(s) + "</span>").join("") +
    (v.subject_id
      ? '<a target="_blank" rel="noopener noreferrer" href="https://bgm.tv/subject/' +
        Number(v.subject_id) +
        '">Bangumi #' +
        Number(v.subject_id) +
        icon("external") +
        "</a>"
      : "") +
    "</div>" +
    btn("change", v.subject_id ? "更换条目" : "选择条目", "swap") +
    "</div></div>"
  );
}
function filteredFiles(v) {
  return v.files.filter((f) => tab === "all" || (tab === "sub") === isSub(f));
}
function renderDetail() {
  const root = $("#detail"),
    v = plan?.items[active];
  if (!v) {
    root.innerHTML =
      empty("还没有可整理的番剧", "选择输入和输出目录，扫描后在这里核对文件。", "folder") +
      '<div class="line" style="justify-content:center;margin:0 0 32px">' +
      btn("startSetting", "设置目录", "folder", "primary") +
      "</div>";
    $("#startSetting").onclick = () => settings();
    return;
  }
  const prior = $(".tablewrap")?.scrollTop || 0;
  const changes = Object.hasOwn(rules, v.key);
  root.innerHTML =
    homeCard(v) +
    '<div class="sectiontop"><h2>文件匹配</h2><span class="count">' +
    v.files.length +
    '</span><div class="grow"></div><div class="tabs">' +
    [
      ["all", "全部"],
      ["video", "视频"],
      ["sub", "字幕"],
    ]
      .map(
        ([key, name]) =>
          '<button data-tab="' + key + '" class="' + (key === tab ? "active" : "") + '">' + name + "</button>",
      )
      .join("") +
    "</div>" +
    (changes
      ? '<span class="sep"></span><button id="reset" class="textbtn">' + icon("refresh") + "还原</button>"
      : "") +
    "</div>" +
    (stale
      ? '<div class="notice info">' + icon("info") + "预览已使用或过期，请重新扫描后再操作。</div>"
      : !v.subject_id
        ? '<div class="notice info">' + icon("info") + "未找到对应的番剧，请先选择条目。</div>"
        : v.missing.length
          ? '<div class="notice">' +
            icon("alert") +
            '<span class="grow nowrap" title="' +
            html(ranges(v.missing)) +
            '">缺少 ' +
            v.missing.length +
            " 集视频：" +
            html(ranges(v.missing)) +
            '</span><button id="gaps">查看详情' +
            icon("right") +
            "</button></div>"
          : !v.episodes.length
            ? '<div class="notice info">' +
              icon("info") +
              (v.files.length
                ? "没有可用的剧集信息，所列文件将保留原名。请检查目标或稍后重新扫描。"
                : "没有可整理的文件。离线模式需要已有的正片缓存，特典目录会跳过。") +
              "</div>"
            : "") +
    '<div class="tablewrap" role="table" aria-label="文件匹配明细"></div><div class="foot"><select id="batch" aria-label="整理范围"><option value="one">当前番剧</option><option value="all">全部番剧</option></select><span class="subtext" id="picked"></span><div class="grow"></div>' +
    btn("download", "导出规则", "export") +
    btn("apply", plan.demo ? "模拟整理" : "整理所选", "play", "primary") +
    "</div>";
  $("#change").onclick = searchSubject;
  if ($("#reset")) $("#reset").onclick = () => editRule(null);
  if ($("#gaps"))
    $("#gaps").onclick = () =>
      openDialog(
        "缺集详情",
        '<p class="muted">' +
          html(v.title) +
          ' · 以下集号未匹配到视频，可能包含未播出的剧集。</p><div class="choices">' +
          v.missing
            .map(
              (n) =>
                '<div class="line" style="padding:6px"><span class="count">' +
                episodeLabel(n) +
                "</span>" +
                html(v.episodes.find((ep) => !ep.special && ep.number === n)?.title || "未命名") +
                "</div>",
            )
            .join("") +
          "</div>",
        btn("cancel", "关闭"),
      );
  $("#batch").value = batch ? "all" : "one";
  $("#batch").onchange = () => {
    batch = $("#batch").value === "all";
    updatePicked();
  };
  $("#download").onclick = exportRules;
  $("#apply").onclick = confirmFiles;
  root.querySelectorAll("[data-tab]").forEach(
    (b) =>
      (b.onclick = () => {
        tab = b.dataset.tab;
        root.querySelectorAll("[data-tab]").forEach((x) => x.classList.toggle("active", x === b));
        renderRows();
      }),
  );
  renderRows();
  $(".tablewrap").scrollTop = prior;
}
function renderRows() {
  const v = plan.items[active],
    files = filteredFiles(v),
    wrap = $(".tablewrap"),
    kinds = new Set(v.episodes.map((ep) => !!ep.special));
  wrap.innerHTML =
    '<div class="row head" role="row"><input type="checkbox" id="all" aria-label="全选当前列表"><div class="file">源文件</div><div class="num">集号</div><div class="dest">目标文件名</div><div class="labelcol" style="text-align:right">状态</div></div>' +
    (files
      .map((f, i) => {
        const locked = !v.subject_id || f.status !== "planned" || stale,
          edited = rules[v.key]?.episodes?.[f.src] != null;
        const label =
          f.status === "existing"
            ? badge("已存在", "off")
            : f.status === "conflict"
              ? badge("重名", "warn")
              : f.episode == null
                ? badge("保留原名", "off")
                : edited
                  ? badge("手动", "violet")
                  : badge("待整理");
        return (
          '<div class="row ' +
          (locked ? "disabled" : "") +
          '" role="row"><input type="checkbox" data-pick="' +
          f.index +
          '" aria-label="选择 ' +
          html(f.src) +
          '" ' +
          (locked ? "disabled " : "") +
          (selected.has(f.index) ? "checked" : "") +
          '><div class="file ' +
          (isSub(f) ? "sub" : "") +
          '" title="' +
          html(f.src) +
          '">' +
          icon(isSub(f) ? "sub" : "video") +
          '<span class="nowrap">' +
          html(baseName(f.src)) +
          '</span></div><div class="num"><select data-ep="' +
          i +
          '" class="' +
          (edited ? "edited" : "") +
          '" aria-label="更改 ' +
          html(f.src) +
          ' 集号" ' +
          (!kinds.has(!!f.special) || stale ? "disabled" : "") +
          "><option>" +
          episodeLabel(f.episode, f.special) +
          '</option></select></div><div class="dest nowrap" title="' +
          html(f.dest) +
          '">' +
          html(baseName(f.dest)) +
          "</div>" +
          label +
          "</div>"
        );
      })
      .join("") ||
      empty("没有对应文件", !v.subject_id ? "请选择条目，或切换到联网模式。" : "此分类下没有匹配文件。"));
  $("#all").onchange = (e) => {
    for (const f of files)
      if (f.status === "planned") {
        if (e.target.checked) selected.add(f.index);
        else selected.delete(f.index);
      }
    renderRows();
  };
  wrap.querySelectorAll("[data-pick]").forEach(
    (c) =>
      (c.onchange = () => {
        const i = +c.dataset.pick;
        if (c.checked) selected.add(i);
        else selected.delete(i);
        updatePicked();
      }),
  );
  wrap.querySelectorAll("[data-ep]").forEach((s) => {
    const f = files[+s.dataset.ep];
    function fill() {
      if (s.dataset.full) return;
      s.dataset.full = "1";
      const opts = v.episodes.filter((ep) => !!ep.special === !!f.special);
      s.replaceChildren(
        new Option("自动识别", "auto"),
        ...opts.map((ep) => new Option(episodeLabel(ep.number, ep.special) + " · " + ep.title, ep.number)),
      );
      s.value = f.episode == null ? "auto" : String(f.episode);
    }
    s.onpointerdown = fill;
    s.onfocus = fill;
    s.onblur = () => {
      if (s.isConnected && !running) {
        s.replaceChildren(new Option(episodeLabel(f.episode, f.special)));
        delete s.dataset.full;
      }
    };
    s.onchange = () => {
      const rule = structuredClone(rules[v.key] || {}),
        entries = Object.assign(Object.create(null), rule.episodes || {});
      if (s.value === "auto") delete entries[f.src];
      else entries[f.src] = Number(s.value);
      rule.episodes = entries;
      editRule(rule);
    };
  });
  updatePicked();
}
function scopeFiles() {
  const items = batch ? plan.items : [plan.items[active]];
  return items.filter((v) => v?.subject_id).flatMap((v) => v.files);
}
function updatePicked() {
  const v = plan.items[active],
    all = v.subject_id ? filteredFiles(v).filter((f) => f.status === "planned") : [],
    n = all.filter((f) => selected.has(f.index)).length;
  $("#all").checked = !!n && n === all.length;
  $("#all").indeterminate = !!n && n !== all.length;
  $("#all").disabled = !all.length || stale;
  const available = scopeFiles(),
    count = available.filter((f) => selected.has(f.index) && f.status === "planned").length;
  $("#picked").innerHTML = "已选 <b>" + count + "</b> / " + available.length + " 个文件";
  $("#apply").disabled = !count || stale;
}

function applyCard(v, c) {
  if (c && c.id === v.subject_id) {
    v.cover = c.cover;
    v.original = c.original;
    v.platform = c.platform;
    v.date = c.date;
  }
}
async function loadCards(snapshot) {
  if (snapshot.offline || snapshot.demo || info.offline) return;
  for (const [i, item] of snapshot.items.entries()) {
    if (snapshot !== plan) return;
    if (!item.subject_id || Object.hasOwn(item, "cover")) continue;
    try {
      let c = cards.get(item.subject_id);
      if (!c) {
        c = await request("card", { id: item.subject_id, use_cn: prefs.use_cn });
        cards.set(c.id, c);
      }
      if (snapshot !== plan) return;
      applyCard(item, c);
      // 没有搜索时，新封面只影响对应行。搜索时原标题也会改变筛选结果。
      if ($("#query").value.trim()) renderList();
      else {
        const art = $('#items [data-show="' + i + '"] .cover');
        if (art) art.outerHTML = cover(item);
      }
      if (item === plan.items[active] && $(".hero")) {
        $(".hero").outerHTML = homeCard(item);
        $("#change").onclick = searchSubject;
      }
    } catch {
      /* Missing artwork must not block local file management. */
    }
  }
}
async function preview(opts, manual, mode = "normal", edited = false) {
  const offline = opts.offline || mode === "offline";
  const body = {
    profile: info.profile,
    base: opts.base,
    anime: opts.anime,
    use_cn: opts.use_cn,
    offline,
    llm: opts.llm && !offline,
    rematch: mode === "rematch",
    overrides: JSON.stringify(manual),
  };
  if (edited && !stale && plan && !plan.demo) body.previous = plan.token;
  const next = await request("preview", body);
  if (!next.offline) for (const item of next.items) applyCard(item, cards.get(item.subject_id));
  return next;
}
function scan(mode = "normal", opts = prefs, manual = rules) {
  if (!opts.base || !opts.anime || (plan?.demo && opts === prefs && !prefs.ready)) {
    settings();
    return;
  }
  const same = norm(opts.base) === norm(prefs.base) && norm(opts.anime) === norm(prefs.anime);
  const desired = same && !plan?.demo ? manual : Object.create(null);
  return wait(mode === "rematch" ? "正在重新匹配番剧…" : "正在扫描并检查目标文件…", async () => {
    const next = await preview(opts, desired, mode);
    prefs = { ...opts, offline: next.offline, llm: opts.llm && !next.offline, ready: true };
    save("prefs", { ...prefs, llm: false });
    rules = desired;
    setPlan(next, same && !plan?.demo);
    loadCards(next);
    const total = next.items.reduce((n, i) => n + i.files.length, 0);
    const msg = next.items.length + " 个条目，" + total + " 个文件";
    record(next.offline ? "离线扫描" : "扫描完成", msg);
    toast("扫描完成 · " + msg + "，未写入媒体");
  });
}
async function editRule(rule) {
  const v = plan.items[active],
    nextRules = Object.assign(Object.create(null), rules);
  if (!rule || (!rule.subject_id && !Object.keys(rule.episodes || {}).length)) delete nextRules[v.key];
  else nextRules[v.key] = rule;
  return rePreview(nextRules);
}
function rePreview(nextRules) {
  return wait("正在更新匹配结果…", async () => {
    const next = plan.demo
      ? { ...demoPreview(nextRules), offline: plan.offline }
      : await preview({ ...prefs, offline: plan.offline }, nextRules, "normal", true);
    rules = nextRules;
    setPlan(next, true);
    loadCards(next);
    toast("预览已更新，尚未写入媒体");
  });
}
function searchSubject() {
  const v = plan.items[active],
    demo = plan.demo;
  if (plan.offline && !demo) return toast("离线模式无法查询新条目，请在目录设置中切换联网模式后再扫描。", true);
  const prompt = demo
    ? "示例库仅在下方六部番剧之间切换，不会影响本地文件。"
    : "输入番剧名或 Bangumi 条目 ID，选择后将重新匹配该目录。";
  openDialog(
    "更换番剧条目",
    '<p class="muted">' +
      prompt +
      '</p><div class="line"><input id="keyword" aria-label="番剧名称或 ID" class="field" placeholder="搜索名称或条目 ID" value="' +
      html(demo ? "" : v.search || v.title) +
      '">' +
      btn("find", "搜索", "search", "primary") +
      '</div><div id="hits" class="choices"></div>',
    btn("cancel", "取消"),
  );
  let serial = 0;
  const lookup = async () => {
    const hits = $("#hits"),
      term = $("#keyword").value.trim(),
      id = ++serial;
    if (!demo && !term) return dialogError("请输入搜索词。");
    $("#dialogError").hidden = true;
    hits.innerHTML = '<div class="empty"><span class="spin"></span>正在搜索…</div>';
    try {
      const results = demo
        ? demoLibrary
            .filter((x) =>
              [x.title, x.original, x.subject_id].join(" ").toLowerCase().includes(term.toLowerCase()),
            )
            .map((x) => ({ ...x, id: x.subject_id }))
        : /^\d+$/.test(term)
          ? [await request("card", { id: Number(term), use_cn: prefs.use_cn })]
          : await request("search", { query: term, use_cn: prefs.use_cn });
      if (serial !== id || !hits.isConnected) return;
      hits.innerHTML =
        results
          .map(
            (x, i) =>
              '<button class="choice ' +
              (x.id === v.subject_id ? "on" : "") +
              '" data-result="' +
              i +
              '">' +
              cover(x) +
              '<div><h3 class="nowrap">' +
              html(x.title) +
              '</h3><small class="nowrap">' +
              html([x.original, x.date?.slice(0, 4), x.platform, "#" + x.id].filter(Boolean).join(" · ")) +
              '</small></div><span class="grow"></span>' +
              icon(x.id === v.subject_id ? "check" : "right") +
              "</button>",
          )
          .join("") || empty("没有搜索结果", "请尝试其他名称或条目 ID", "search");
      hits.querySelectorAll("[data-result]").forEach(
        (b) =>
          (b.onclick = () => {
            const x = results[b.dataset.result];
            if (!demo) cards.set(x.id, x);
            dialog.close();
            editRule(x.id === v.subject_id ? { ...rules[v.key], subject_id: x.id } : { subject_id: x.id });
          }),
      );
    } catch (e) {
      if (serial === id && hits.isConnected) {
        hits.innerHTML = "";
        dialogError(e.message);
      }
    }
  };
  $("#find").onclick = lookup;
  $("#keyword").onkeydown = (e) => {
    if (e.key === "Enter") lookup();
  };
  $("#keyword").focus();
  $("#keyword").select();
  lookup();
}
function exportRules() {
  const output = Object.create(null);
  for (const v of plan.items) {
    if (!v.subject_id) continue;
    const episodes = Object.create(null),
      seen = new Set();
    for (const f of v.files)
      if (f.episode != null && !seen.has(f.dest.toLowerCase())) {
        episodes[f.src] = f.episode;
        seen.add(f.dest.toLowerCase());
      }
    output[v.key] = { subject_id: v.subject_id, episodes };
  }
  const blob = URL.createObjectURL(
    new Blob([JSON.stringify(output, null, 2) + "\n"], { type: "application/json" }),
  );
  const link = document.createElement("a");
  link.href = blob;
  link.download = plan.demo ? "aaa-demo.json" : "aaa-overrides.json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(blob), 1000);
  toast("已导出整份匹配规则");
}
function confirmFiles() {
  const v = plan.items[active],
    files = scopeFiles().filter((f) => selected.has(f.index) && f.status === "planned");
  if (!files.length || stale) return;
  const demo = plan.demo;
  openDialog(
    demo ? "模拟整理" : "确认整理所选文件",
    '<div class="notice info">' +
      icon("info") +
      (demo
        ? "这是示例库，只模拟操作，不会读写你的文件。"
        : "优先创建硬链接，跨盘时可能复制。不会覆盖已有目标。") +
      "</div><h3>" +
      (batch ? "全部番剧" : html(v.title)) +
      " · " +
      files.length +
      " 个文件</h3>" +
      (!demo ? '<p class="muted">输出至 ' + html(plan.anime) + "</p>" : "") +
      '<div class="choices">' +
      files
        .map(
          (f) =>
            '<div class="file" style="padding:5px 0">' +
            icon(isSub(f) ? "sub" : "video") +
            '<span class="nowrap" title="' +
            html(f.dest) +
            '">' +
            html(f.dest) +
            "</span></div>",
        )
        .join("") +
      "</div>",
    btn("cancel", "取消") + btn("confirm", demo ? "确认模拟" : "确认整理", "check", "primary"),
  );
  $("#confirm").onclick = () => {
    dialog.close();
    wait("正在核对源文件并整理…", async () => {
      let message;
      if (demo) {
        files.forEach((f) => (f.status = "existing"));
        message = "模拟完成 · " + files.length + " 个文件，未写入磁盘";
      } else {
        stale = true;
        const result = await request("commit", { token: plan.token, indices: files.map((f) => f.index) });
        message =
          "硬链接 " +
          result.linked +
          " · 复制 " +
          result.copied +
          " · 跳过 " +
          result.skipped +
          (result.cache_warning === "CacheChanged"
            ? "；已保留其他进程更新的缓存"
            : result.cache_warning ? "；缓存保存失败：" + result.cache_warning : "");
        files.forEach((f) => (f.status = "existing"));
      }
      record(demo ? "模拟整理" : "整理完成", (batch ? "全部番剧" : v.title) + " · " + message);
      for (const f of files) selected.delete(f.index);
      render();
      toast(message);
      if (!demo) {
        try {
          const next = await preview({ ...prefs, offline: plan.offline }, rules);
          setPlan(next, true);
          loadCards(next);
        } catch {
          toast("整理已执行，刷新预览失败，请重新扫描。", true);
        }
      }
    });
  };
}
function settings(draft = prefs) {
  openDialog(
    "目录设置",
    '<p class="muted">选择存放番剧子目录的位置，以及整理后的输出位置。目录与扫描偏好按启动配置保存在此浏览器，不会改写原配置。</p>' +
      field("base", "输入目录", draft.base, btn("browseBase", "浏览", "folder")) +
      field("anime", "输出目录", draft.anime, btn("browseAnime", "浏览", "folder")) +
      check("use_cn", "优先使用中文名称", draft.use_cn) +
      check("offline", "仅使用离线缓存（不请求 Bangumi）", draft.offline || info.offline, info.offline) +
      (info.has_llm
        ? check("llm", "本页启用 OpenRouter 辅助识别（可能产生费用）", draft.llm, draft.offline || info.offline)
        : "") +
      '<p class="muted">输入与输出不能相同或互相嵌套。建议放在同一磁盘，以便使用硬链接。</p>',
    btn("cancel", "取消") + btn("save", "保存并扫描", "scan", "primary"),
  );
  $("#offline").onchange = () => {
    const llm = $("#llm");
    if (!llm) return;
    llm.disabled = $("#offline").checked;
    if (llm.disabled) llm.checked = false;
  };
  function read() {
    return {
      base: $("#base").value.trim(),
      anime: $("#anime").value.trim(),
      offline: $("#offline").checked,
      use_cn: $("#use_cn").checked,
      llm: !!$("#llm")?.checked,
    };
  }
  $("#browseBase").onclick = () => browse(read(), "base");
  $("#browseAnime").onclick = () => browse(read(), "anime");
  $("#save").onclick = async () => {
    const opts = read();
    if (!opts.base || !opts.anime) return dialogError("请填写输入目录和输出目录。");
    if (norm(opts.base) === norm(opts.anime)) return dialogError("输入和输出目录不能相同。");
    const saveBtn = $("#save");
    saveBtn.disabled = true;
    saveBtn.textContent = "检查目录…";
    try {
      await request("folders", { path: opts.base });
      // 检查目录时可能已取消、重新打开设置或修改了路径。
      if (!dialog.open || !saveBtn.isConnected) return;
      if (JSON.stringify(opts) !== JSON.stringify(read())) throw Error("设置已更改，请重新保存。");
      dialog.close();
      scan("normal", opts);
    } catch (e) {
      if (!dialog.open || !saveBtn.isConnected) return;
      dialogError(e.message);
      saveBtn.disabled = false;
      saveBtn.textContent = "保存并扫描";
    }
  };
}
function browse(draft, key) {
  openDialog(
    key === "base" ? "选择输入目录" : "选择输出目录",
    '<div class="line"><input class="field" id="address" aria-label="目录路径" value="' +
      html(draft[key]) +
      '">' +
      btn("go", "前往") +
      '</div><div id="directories" class="choices"></div>',
    btn("back", "返回设置") + btn("choose", "使用此目录", "check", "primary"),
  );
  const address = $("#address"),
    list = $("#directories"),
    choose = $("#choose");
  let latest = 0;
  async function show(path) {
    const id = ++latest;
    choose.disabled = true;
    $("#dialogError").hidden = true;
    try {
      const folder = await request("folders", { path });
      if (id !== latest || !address.isConnected) return;
      address.value = folder.path;
      list.innerHTML =
        (folder.parent ? '<button class="choice" id="parent">' + icon("up") + "上一级</button>" : "") +
        folder.dirs
          .map(
            (d, i) =>
              '<button class="choice" data-dir="' +
              i +
              '">' +
              icon("folder") +
              '<span class="nowrap">' +
              html(d) +
              '</span><span class="grow"></span>' +
              icon("right") +
              "</button>",
          )
          .join("");
      if ($("#parent")) $("#parent").onclick = () => show(folder.parent);
      list
        .querySelectorAll("[data-dir]")
        .forEach(
          (b) =>
            (b.onclick = () => show(folder.path.replace(/[\\/]$/, "") + folder.sep + folder.dirs[b.dataset.dir])),
        );
      list.scrollTop = 0;
      choose.disabled = false;
      choose.onclick = () => settings({ ...draft, [key]: folder.path });
    } catch (e) {
      if (id === latest && address.isConnected) {
        list.innerHTML = '<button class="choice" id="cwd">' + icon("folder") + "打开服务工作目录</button>";
        $("#cwd").onclick = () => show("");
        dialogError(e.message + " 可在上方直接输入目录，如 D:/。");
      }
    }
  }
  $("#go").onclick = () => show(address.value);
  address.onkeydown = (e) => {
    if (e.key === "Enter") show(address.value);
  };
  address.oninput = () => (choose.disabled = true);
  $("#back").onclick = () => settings(draft);
  show(draft[key]);
}
function activity() {
  historyOpen = true;
  $("#activity").hidden = false;
  $("#dashboard").hidden = true;
  $("#work").classList.remove("on");
  $("#history").classList.add("on");
  $("#activity").innerHTML =
    '<div class="titlebar"><div><h1>操作记录</h1><p class="subtext">仅保留本浏览器最近 60 条操作</p></div>' +
    btn("clear", "清空记录", "clear") +
    '</div><div class="panel records">' +
    (records
      .map(
        (r) =>
          '<div class="record">' +
          icon("history") +
          "<strong>" +
          html(r.label) +
          '</strong><span class="muted">' +
          html(r.description) +
          '</span><div class="grow"></div><time>' +
          html(r.time) +
          "</time></div>",
      )
      .join("") || empty("暂无操作记录", "扫描和整理结果会显示在这里。", "history")) +
    "</div>";
  $("#clear").disabled = !records.length;
  $("#clear").onclick = () => {
    records = [];
    save("records", []);
    activity();
  };
}
$("#work").onclick = showDashboard;
$("#history").onclick = activity;
$("#settings").onclick = $("#folders").onclick = () => {
  if (prefs) settings();
};
$("#scan").onclick = () => scan();
$("#options").onclick = () => {
  if (!prefs || !plan) return;
  const menu = $("#menu");
  if (!menu.hidden) {
    menu.hidden = true;
    return;
  }
  menu.hidden = false;
  const list = [
    ["offline", "离线扫描", "box"],
    ["rematch", "重新匹配", "refresh"],
    ["import", "导入纠错规则", "import"],
    ["demo", "浏览示例库", "play"],
  ];
  menu.innerHTML = list
    .map(
      ([id, name, ic]) =>
        '<button data-action="' +
        id +
        '" ' +
        (id === "rematch" && prefs.offline ? "disabled" : "") +
        ">" +
        icon(ic) +
        name +
        "</button>",
    )
    .join("");
  menu.querySelectorAll("button").forEach(
    (b) =>
      (b.onclick = () => {
        menu.hidden = true;
        const action = b.dataset.action;
        if (action === "demo") return example();
        if (action === "import") return $("#importFile").click();
        scan(action);
      }),
  );
};
function normalizePaths(entries) {
  if (!entries || typeof entries !== "object" || Array.isArray(entries)) throw Error("请使用 AAA 导出的纠错规则。");
  const result = Object.create(null);
  for (const [key, value] of Object.entries(entries)) {
    const path = norm(key);
    if (Object.hasOwn(result, path)) throw Error(errors.DuplicateOverride);
    result[path] = value;
  }
  return result;
}
$("#importFile").onchange = async (e) => {
  const file = e.target.files[0];
  if (!file) return;
  e.target.value = "";
  try {
    if (file.size >= 4 * 1024 * 1024) throw Error("纠错文件不能超过 4 MiB。");
    const parsed = normalizePaths(JSON.parse((await file.text()).replace(/^\uFEFF/, "")));
    for (const rule of Object.values(parsed)) {
      if (!rule || typeof rule !== "object" || Array.isArray(rule)) throw Error("请使用 AAA 导出的纠错规则。");
      if (Object.hasOwn(rule, "episodes")) rule.episodes = normalizePaths(rule.episodes);
    }
    await rePreview(parsed);
  } catch (err) {
    toast(err.message, true);
  }
};
document.addEventListener("click", (e) => {
  if (!e.target.closest(".split")) $("#menu").hidden = true;
  if (!e.target.closest(".aside-top")) $(".popup")?.remove();
});
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    $("#menu").hidden = true;
    $(".popup")?.remove();
  }
});
async function init() {
  try {
    info = await request("info");
    $(".brand").title = "Anime Auto Arrange v" + info.version;
    records = load("records", []);
    const stored = load("prefs", null);
    prefs = stored || {
      base: info.base,
      anime: info.anime,
      offline: info.offline,
      use_cn: info.use_cn,
      llm: false,
      ready: info.configured,
    };
    prefs.llm = false;
    if (info.offline) prefs.offline = true;
    if (!prefs.ready) example();
    else {
      setPlan({ items: [], offline: prefs.offline });
      await scan();
    }
  } catch (err) {
    $("#paths").textContent = err.message;
    $("#detail").innerHTML = empty("未能连接控制台", err.message, "alert");
    service(false);
  }
}
init();
