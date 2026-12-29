"use strict";

// 仅用于示例库：作品和正片集名来自 Bangumi v0，文件、缺集和已有状态均为模拟。
function demoPreview(rules = {}) {
  const library = [
    {
      id: 400602,
      title: "葬送的芙莉莲",
      original: "葬送のフリーレン",
      date: "2023-09-29",
      cover: "https://lain.bgm.tv/pic/cover/l/13/c5/400602_ZI8Y9.jpg",
      group: "桜都字幕组",
      count: 6,
      titles: [
        "冒险结束",
        "不见得一定是靠魔法…",
        "杀人魔法",
        "灵魂长眠之地",
        "死者的幻影",
        "村子的英雄",
        "童话般的事物",
        "葬送的芙莉莲",
        "断头台阿乌拉",
        "强大的魔法使",
        "北方诸国的严冬",
        "真正的勇者",
        "同类厌恶",
        "年轻人的特权",
        "麻烦事的气味",
        "长寿朋友",
        "那就多保重了",
        "一级魔法使选拔测验",
        "精心安排的计划",
        "必要的杀戮",
        "魔法的世界",
        "下次开始就是敌人",
        "攻略迷宫",
        "完美的复制体",
        "致命破绽",
        "魔法的高深之处",
        "人类的时代",
        "因为下次再见时会很难为情",
      ],
    },
    {
      id: 420628,
      title: "药屋少女的呢喃",
      original: "薬屋のひとりごと",
      date: "2023-10-21",
      cover: "https://lain.bgm.tv/pic/cover/l/fe/31/420628_2ZEz0.jpg",
      group: "WEB-DL",
      count: 24,
      existing: 3,
      subtitles: [1, 2, 3],
      titles: [
        "猫猫",
        "冷漠的药师",
        "幽灵作祟",
        "威胁",
        "秘密行动",
        "游园会",
        "返家",
        "麦秆",
        "自杀或他杀？",
        "蜂蜜",
        "减二为一",
        "宦官与妓女",
        "外廷勤务",
        "新人淑妃",
        "鱼脍",
        "铅",
        "游览街市",
        "罗汉",
        "偶然或必然",
        "曼陀罗花",
        "赎身计",
        "蓝玫瑰",
        "凤仙花与酢浆草",
        "壬氏与猫猫",
      ],
    },
    {
      id: 395378,
      title: "迷宫饭",
      original: "ダンジョン飯",
      date: "2024-01-04",
      cover: "https://lain.bgm.tv/pic/cover/l/c5/88/395378_jztpO.jpg",
      group: "WEBRip",
      count: 12,
      omit: [5, 9],
      subtitles: [5, 6],
      titles: [
        "清汤锅与挞",
        "烤蛇尾鸡/蛋包饭/什锦天妇罗",
        "活动铠甲",
        "炖煮卷心菜/兽人",
        "点心/冰糕",
        "宫廷料理/盐煮",
        "水栖马/杂烩粥/蒲烧",
        "木莓/烤肉",
        "触手怪/浓汤",
        "巨蛙/地面诸事",
        "炎龙1",
        "炎龙2",
        "炎龙3/良药",
        "大海蛇",
        "树精/鸡蛇",
        "清洁工/味醂鱼干",
        "鹰身女妖/合成兽",
        "变形怪",
        "山姥/梦魔",
        "冰魔像/植物羊",
        "蛋/黄金国",
        "狮鹫/使魔",
        "狮鹫肉汤/饺子1",
        "饺子2/培根煎蛋",
      ],
    },
    {
      id: 27364,
      title: "冰菓",
      original: "氷菓",
      date: "2012-04-22",
      cover: "https://lain.bgm.tv/pic/cover/l/cd/38/27364_1ZFmr.jpg",
      group: "BDRip",
      count: 22,
      existing: 22,
      titles: [
        "富有传统的古籍社之再生",
        "值得夸耀的古籍社之活动",
        "内情尚存的古籍部之末裔",
        "辉煌光荣的古籍部之昔日",
        "历史悠久的古籍部之真相",
        "犯下大罪",
        "原形毕露",
        "去参加试映会吧！",
        "古丘废村杀人事件",
        "万人的死角",
        "愚者的片尾",
        "无限堆积的「那个」",
        "黄昏之际伴尸骨",
        "Wild Fire",
        "十文字事件",
        "最后的目标",
        "库特莉亚芙卡的排序",
        "峰峦是否天晴",
        "心里有数的人",
        "开门大吉",
        "手工巧克力事件",
        "绕远的雏鸟",
      ],
    },
    {
      id: 183878,
      title: "紫罗兰永恒花园",
      original: "ヴァイオレット・エヴァーガーデン",
      date: "2018-01-10",
      cover: "https://lain.bgm.tv/pic/cover/l/1e/e2/183878_Fef1o.jpg",
      group: "BluRay",
      count: 13,
      omit: [8, 12],
      subtitles: [1, 12],
      titles: [
        "“爱”与自动手记人偶",
        "“回不来了”",
        "“希望你成为出色的自动手记人偶”",
        "“你将不再是道具，而是成为人如其名的人”",
        "“写替人结缘的书信吗？”",
        "“在某处的星空下”",
        "“　　　　”",
        "“薇尔莉特・伊芙加登” 前篇",
        "“薇尔莉特・伊芙加登” 后篇",
        "“心爱的人 永远守护着你”",
        "“再也不想让任何人死去”",
        "自动手记人偶与“爱” 前篇",
        "自动手记人偶与“爱” 后篇",
      ],
    },
    {
      id: 328609,
      title: "孤独摇滚！",
      original: "ぼっち・ざ・ろっく！",
      date: "2022-10-08",
      cover: "https://lain.bgm.tv/pic/cover/l/e2/e7/328609_2EHLJ.jpg",
      group: "BDRip",
      count: 12,
      titles: [
        "翻转孤独",
        "明天见",
        "火速增员",
        "跳跃的女孩（们）",
        "不会飞的鱼",
        "八景",
        "到你的家里",
        "孤独摇滚",
        "江之岛电扶梯",
        "黑夜之后",
        "十二进位法的黄昏",
        "晨光落在你身上",
      ],
    },
  ];

  const pad = (n) => String(n).padStart(2, "0");
  const folder = (show) => `[${show.group}] ${show.title} [1080p]`;
  const byId = new Map(library.map((show) => [show.id, show]));
  for (const key of Object.keys(rules)) {
    if (!library.some((show) => folder(show) === key)) throw new Error(`示例库中没有此目录：${key}`);
  }

  let index = 0;
  const items = library.map((input) => {
    const key = folder(input);
    const rule = rules[key] ?? {};
    const show = byId.get(Number(rule.subject_id ?? input.id));
    if (!show) throw new Error("示例库只能选择这六部动画的 Bangumi 条目。");
    const episodes = show.titles.map((title, i) => ({ number: i + 1, title }));
    const sources = [];
    for (let n = 1; n <= input.count; n++) {
      const stem = `[${input.group}] ${input.title} - ${pad(n)} [1080p]`;
      if (!input.omit?.includes(n)) sources.push({ src: stem + ".mkv", n, suffix: ".mkv" });
      if (input.subtitles?.includes(n)) sources.push({ src: stem + ".zh-Hans.ass", n, suffix: ".zh-Hans.ass" });
    }

    // 手动指定优先。字幕可以与视频共用集号，但两个视频不能手动指向同一集。
    const manual = new Map();
    const claimed = new Set();
    for (const [src, value] of Object.entries(rule.episodes ?? {})) {
      const file = sources.find((f) => f.src === src);
      if (!file) throw new Error(`示例库中找不到文件：${src}`);
      const n = Number(value);
      if (!Number.isInteger(n) || n < 1 || n > episodes.length) {
        throw new Error(`《${show.title}》共 ${episodes.length} 集，请检查指定的集号：${value}`);
      }
      if (file.suffix === ".mkv") {
        if (claimed.has(n)) throw new Error(`不能将两个视频都指定为第 ${n} 集。`);
        claimed.add(n);
      }
      manual.set(src, n);
    }

    const present = new Set();
    const files = sources.map(({ src, n, suffix }) => {
      const video = suffix === ".mkv";
      // 换成更短的作品，或自动集号被手动占用时，保留源文件名。
      const auto = n <= episodes.length && !(video && claimed.has(n)) ? n : null;
      const episode = manual.get(src) ?? auto;
      let name = src;
      if (episode !== null) {
        const title = episodes[episode - 1].title.replace(/[\\/:*?"<>|]/g, "_");
        name = `E${pad(episode)} - ${title}${suffix}`;
        if (video) present.add(episode);
      }
      const existing = video && episode !== null && episode <= (show.existing ?? 0);
      return {
        index: index++,
        src,
        dest: `${show.title}/${name}`,
        status: existing ? "existing" : "planned",
        episode,
      };
    });

    return {
      key,
      input: key,
      title: show.title,
      original: show.original,
      subject_id: show.id,
      search: input.title,
      source: rule.subject_id == null ? "api" : "manual",
      platform: "TV",
      date: show.date,
      cover: show.cover,
      missing: episodes.map((ep) => ep.number).filter((n) => !present.has(n)),
      episodes,
      files,
    };
  });
  return { demo: true, token: "demo", items };
}
